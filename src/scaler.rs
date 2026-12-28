use std::collections::HashMap;
use std::pin::pin;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use anyhow::{Context, Result, anyhow, ensure};
use secrecy::{ExposeSecret, SecretString};
use tokio::sync::Notify;
use tokio::time::{Instant, sleep, sleep_until, timeout};
use tokio_util::sync::CancellationToken;
use tokio_util::task::TaskTracker;
use tracing::{error, info, warn};

use crate::scaleset::{Job, JobEvent, JobQueue, Message, Removal, RunnerApi};
use crate::tart::{Input, Vms};

pub const VM_PREFIX: &str = "xr-";

const START_RUNNER: &str = r#"IFS= read -r ACTIONS_RUNNER_INPUT_JITCONFIG
export ACTIONS_RUNNER_INPUT_JITCONFIG
cd "$HOME/actions-runner" && exec ./run.sh < /dev/null"#;

const COMPLETED_GRACE: Duration = Duration::from_secs(30);
const RETRY_BASE: Duration = Duration::from_secs(5);
const RETRY_MAX: Duration = Duration::from_secs(300);
const API_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, Clone)]
pub struct Settings {
    pub image: String,
    pub max: usize,
    pub warm: usize,
    pub boot_timeout: Duration,
    pub idle_timeout: Duration,
    pub job_timeout: Duration,
    pub allowed_repositories: Vec<String>,
}

pub struct Scaler<V, G> {
    settings: Settings,
    vms: Arc<V>,
    github: Arc<G>,
    tasks: TaskTracker,
    give_up: CancellationToken,
    state: Mutex<State>,
}

#[derive(Default)]
struct State {
    closed: bool,
    runners: HashMap<String, Runner>,
    assigned: usize,
    failures: u32,
    not_before: Option<Instant>,
}

impl State {
    // A short job can end before its messages arrive, and then its VM was
    // counted as a failed start.
    fn clear_backoff(&mut self, late: &Job) {
        if late.runner_name.starts_with(VM_PREFIX) {
            self.failures = 0;
            self.not_before = None;
        }
    }
}

#[derive(Default)]
struct Runner {
    stop: CancellationToken,
    reason: Option<&'static str>,
    changed: Arc<Notify>,
    started: Option<Instant>,
    completed: Option<Instant>,
    finishing: bool,
}

impl Runner {
    fn stop(&mut self, reason: &'static str) {
        self.reason.get_or_insert(reason);
        self.stop.cancel();
    }
}

enum Deadline {
    Completed,
    JobTimeout,
    Idle,
}

fn backoff(attempt: u32) -> Duration {
    (RETRY_BASE * 2u32.pow(attempt.min(6))).min(RETRY_MAX)
}

fn new_name() -> Result<String> {
    let mut bytes = [0u8; 8];
    getrandom::fill(&mut bytes).map_err(|e| anyhow!("random source: {e}"))?;
    Ok(format!("{VM_PREFIX}{:016x}", u64::from_be_bytes(bytes)))
}

impl<V: Vms, G: RunnerApi> Scaler<V, G> {
    pub fn new(settings: Settings, vms: Arc<V>, github: Arc<G>) -> Arc<Self> {
        Arc::new(Self {
            settings,
            vms,
            github,
            tasks: TaskTracker::new(),
            give_up: CancellationToken::new(),
            state: Mutex::default(),
        })
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub async fn handle(self: &Arc<Self>, queue: &impl JobQueue, message: Message) -> Result<()> {
        let mut wanted = Vec::new();
        for event in &message.events {
            if let JobEvent::JobAvailable(job) = event {
                if self.allowed(job) {
                    wanted.push(job.runner_request_id);
                } else {
                    warn!(repository = ?job.repository(), job = ?job.job_id, "refusing job");
                }
            }
        }
        if !wanted.is_empty() {
            queue.acquire(&wanted).await?;
        }
        for event in &message.events {
            match event {
                JobEvent::JobStarted(job) => self.job_started(job),
                JobEvent::JobCompleted(job) => self.job_completed(job),
                JobEvent::JobAvailable(_) | JobEvent::Other => {}
            }
        }
        if let Some(statistics) = message.statistics {
            self.state().assigned = statistics.total_assigned_jobs;
        }
        self.converge();
        Ok(())
    }

    fn allowed(&self, job: &Job) -> bool {
        let list = &self.settings.allowed_repositories;
        let repository = job.repository();
        list.is_empty() || list.iter().any(|r| r.eq_ignore_ascii_case(&repository))
    }

    fn job_started(&self, job: &Job) {
        let mut state = self.state();
        let Some(runner) = state.runners.get_mut(&job.runner_name) else {
            return state.clear_backoff(job);
        };
        if !self.allowed(job) {
            error!(vm = job.runner_name, repository = ?job.repository(), "job is not allowed");
            runner.stop("repository is not allowed");
            return;
        }
        if runner.started.is_none() {
            runner.started = Some(Instant::now());
            runner.changed.notify_one();
        }
        info!(
            vm = job.runner_name,
            repository = ?job.repository(),
            job = ?job.job_id,
            workflow = ?job.job_workflow_ref,
            event = ?job.event_name,
            run = job.workflow_run_id,
            "job started"
        );
    }

    fn job_completed(&self, job: &Job) {
        let mut state = self.state();
        let Some(runner) = state.runners.get_mut(&job.runner_name) else {
            return state.clear_backoff(job);
        };
        if runner.completed.is_none() {
            info!(vm = job.runner_name, job = ?job.job_id, result = ?job.result, "job completed");
            runner.completed = Some(Instant::now());
            runner.changed.notify_one();
        }
    }

    pub fn converge(self: &Arc<Self>) {
        let mut state = self.state();
        if state.closed || state.not_before.is_some_and(|t| Instant::now() < t) {
            return;
        }
        let live = state.runners.values().filter(|r| !r.finishing && r.completed.is_none()).count();
        let wanted = self.settings.max.min(self.settings.warm.saturating_add(state.assigned));
        let free = self.settings.max.saturating_sub(state.runners.len());
        for _ in 0..wanted.saturating_sub(live).min(free) {
            let name = match new_name() {
                Ok(name) => name,
                Err(err) => return error!("{err:#}"),
            };
            let runner = Runner::default();
            let (stop, changed) = (runner.stop.clone(), runner.changed.clone());
            state.runners.insert(name.clone(), runner);
            let scaler = Arc::clone(self);
            self.tasks.spawn(async move { scaler.run(name, stop, changed).await });
        }
    }

    async fn run(self: Arc<Self>, name: String, stop: CancellationToken, changed: Arc<Notify>) {
        let started = tokio::select! {
            result = self.boot(&name) => result,
            () = stop.cancelled() => Err(anyhow!("stopped during start")),
        };
        let (id, removed) = match started {
            Ok((id, jit, exited)) => {
                info!(vm = name, "VM is ready");
                (Some(id), self.supervise(&name, id, &jit, &exited, &stop, &changed).await)
            }
            Err(err) => {
                warn!(vm = name, "VM did not start: {err:#}");
                (None, false)
            }
        };

        let completed = {
            let mut state = self.state();
            let runner = state.runners.entry(name.clone()).or_default();
            runner.finishing = true;
            info!(vm = name, reason = runner.reason.unwrap_or("finished"), "destroying VM");
            let completed = runner.completed.is_some();
            let useful = completed || runner.started.is_some() || removed;
            if useful {
                state.failures = 0;
            } else if runner.reason.is_none() {
                let wait = backoff(state.failures);
                state.failures += 1;
                state.not_before = Some(Instant::now() + wait);
                error!(vm = name, retry_in = ?wait, "the VM ended without a job");
            }
            completed
        };
        if !self.destroy(&name).await {
            return;
        }
        if let Some(id) = id
            && !completed
            && !removed
        {
            match timeout(API_TIMEOUT, self.github.remove_runner(id)).await {
                Ok(Ok(_)) => {}
                Ok(Err(err)) => warn!(vm = name, "cannot remove the runner from GitHub: {err:#}"),
                Err(_) => warn!(vm = name, "cannot remove the runner from GitHub: timeout"),
            }
        }

        // The cached job count can still include a job whose completion is not
        // reported yet. In that case the next message decides about a new VM.
        let settled = self
            .state()
            .runners
            .remove(&name)
            .is_none_or(|r| r.completed.is_some() || r.started.is_none());
        if settled {
            self.converge();
        }
    }

    async fn boot(&self, name: &str) -> Result<(i64, SecretString, CancellationToken)> {
        self.vms.clone_vm(&self.settings.image, name).await?;
        let exited = self.vms.start(name)?;
        let prepare = async {
            self.vms.wait_ready(name).await?;
            self.github.create_runner(name).await
        };
        let runner = tokio::select! {
            result = timeout(self.settings.boot_timeout, prepare) => result.context("boot timeout")??,
            () = exited.cancelled() => return Err(anyhow!("the VM exited")),
        };
        Ok((runner.id, runner.config, exited))
    }

    async fn supervise(
        &self,
        name: &str,
        id: i64,
        jit: &SecretString,
        exited: &CancellationToken,
        stop: &CancellationToken,
        changed: &Notify,
    ) -> bool {
        let line = SecretString::from(format!("{}\n", jit.expose_secret()));
        let mut job = pin!(self.vms.exec(name, START_RUNNER, &[], Input::Secret(line)));
        let mut idle_until = Instant::now() + self.settings.idle_timeout;
        loop {
            let (at, kind) = self.deadline(name, idle_until);
            tokio::select! {
                result = &mut job => {
                    if let Err(err) = result {
                        warn!(vm = name, "runner failed: {err:#}");
                    }
                    return false;
                }
                () = stop.cancelled() => return false,
                () = exited.cancelled() => {
                    warn!(vm = name, "the VM exited");
                    return false;
                }
                () = changed.notified() => {}
                () = sleep_until(at) => match kind {
                    Deadline::Completed => return false,
                    Deadline::JobTimeout => {
                        error!(vm = name, "job timeout");
                        return false;
                    }
                    // GitHub refuses to remove a runner that has a job, so a job
                    // that starts at this moment survives.
                    Deadline::Idle => {
                        match timeout(API_TIMEOUT, self.github.remove_runner(id)).await {
                            Ok(Ok(Removal::Removed)) => return true,
                            Ok(Ok(Removal::Busy)) => {
                                if let Some(r) = self.state().runners.get_mut(name) {
                                    r.started.get_or_insert_with(Instant::now);
                                }
                            }
                            Ok(Err(_)) | Err(_) => {
                                warn!(vm = name, "cannot remove the idle runner, will retry");
                                idle_until = Instant::now() + Duration::from_secs(60);
                            }
                        }
                    }
                },
            }
        }
    }

    fn deadline(&self, name: &str, idle_until: Instant) -> (Instant, Deadline) {
        let state = self.state();
        let runner = state.runners.get(name);
        if let Some(at) = runner.and_then(|r| r.completed) {
            (at + COMPLETED_GRACE, Deadline::Completed)
        } else if let Some(at) = runner.and_then(|r| r.started) {
            (at + self.settings.job_timeout, Deadline::JobTimeout)
        } else {
            (idle_until, Deadline::Idle)
        }
    }

    async fn destroy(&self, name: &str) -> bool {
        for attempt in 0.. {
            let wait = async {
                match self.vms.destroy(name).await {
                    Ok(()) => return true,
                    Err(err) => error!(vm = name, "the slot stays in use: {err:#}"),
                }
                sleep(backoff(attempt)).await;
                false
            };
            tokio::select! {
                done = wait => if done { return true },
                () = self.give_up.cancelled() => return false,
            }
        }
        false
    }

    pub async fn shutdown(&self, limit: Duration) -> Result<()> {
        {
            let mut state = self.state();
            state.closed = true;
            for runner in state.runners.values_mut() {
                runner.stop("shutdown");
            }
        }
        self.tasks.close();
        if timeout(limit, self.tasks.wait()).await.is_err() {
            self.give_up.cancel();
        }
        let left = self.state().runners.len();
        ensure!(left == 0, "{left} VMs still exist, the next start removes them");
        Ok(())
    }
}

#[cfg(test)]
mod tests;
