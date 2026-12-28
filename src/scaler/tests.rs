use std::sync::atomic::{AtomicBool, AtomicI64, AtomicUsize, Ordering::SeqCst};

use super::*;
use crate::scaleset::{JitRunner, Statistics};
use crate::tart::fake::FakeVms;

#[derive(Default)]
struct FakeGitHub {
    next: AtomicI64,
    removed: Mutex<Vec<i64>>,
    busy: AtomicBool,
}

impl RunnerApi for FakeGitHub {
    async fn create_runner(&self, name: &str) -> Result<JitRunner> {
        let id = self.next.fetch_add(1, SeqCst) + 1;
        Ok(JitRunner { id, config: format!("jit-{name}").into() })
    }

    async fn remove_runner(&self, id: i64) -> Result<Removal> {
        if self.busy.load(SeqCst) {
            return Ok(Removal::Busy);
        }
        self.removed.lock().unwrap().push(id);
        Ok(Removal::Removed)
    }
}

#[derive(Default)]
struct FakeQueue {
    acquired: Mutex<Vec<i64>>,
    failures: AtomicUsize,
}

impl JobQueue for FakeQueue {
    async fn acquire(&self, ids: &[i64]) -> Result<()> {
        let failing = self.failures.try_update(SeqCst, SeqCst, |n| n.checked_sub(1)).is_ok();
        ensure!(!failing, "offline");
        self.acquired.lock().unwrap().extend(ids);
        Ok(())
    }
}

struct Rig {
    vms: Arc<FakeVms>,
    github: Arc<FakeGitHub>,
    queue: FakeQueue,
    scaler: Arc<Scaler<FakeVms, FakeGitHub>>,
}

fn rig(max: usize, warm: usize) -> Rig {
    let settings = Settings {
        image: "image-1".into(),
        max,
        warm,
        boot_timeout: Duration::from_secs(300),
        idle_timeout: Duration::from_secs(3600),
        job_timeout: Duration::from_secs(7200),
        allowed_repositories: vec!["org/app".into()],
    };
    let (vms, github) = (Arc::<FakeVms>::default(), Arc::<FakeGitHub>::default());
    let scaler = Scaler::new(settings, vms.clone(), github.clone());
    Rig { vms, github, queue: FakeQueue::default(), scaler }
}

impl Rig {
    async fn send(&self, assigned: usize, events: Vec<JobEvent>) {
        let statistics = Some(Statistics { total_assigned_jobs: assigned });
        self.scaler.handle(&self.queue, Message { id: 1, statistics, events }).await.unwrap();
        settle().await;
    }

    fn only(&self) -> String {
        let names = self.vms.names();
        assert_eq!(names.len(), 1, "{names:?}");
        names[0].clone()
    }
}

async fn settle() {
    sleep(Duration::from_millis(1)).await;
}

fn job(runner: &str, repository: &str) -> Job {
    Job {
        runner_request_id: 7,
        owner_name: "org".into(),
        repository_name: repository.into(),
        runner_name: runner.into(),
        ..Job::default()
    }
}

#[tokio::test(start_paused = true)]
async fn one_vm_per_job_and_never_reused() {
    let rig = rig(2, 0);
    rig.send(1, vec![JobEvent::JobAvailable(job("", "app"))]).await;
    assert_eq!(*rig.queue.acquired.lock().unwrap(), [7]);
    let first = rig.only();
    assert_eq!(*rig.vms.secrets.lock().unwrap(), [format!("jit-{first}\n")]);
    assert!(!rig.vms.calls.lock().unwrap().iter().any(|c| c.contains("jit-")));

    let started = || vec![JobEvent::JobStarted(job(&first, "app"))];
    rig.send(1, started()).await;
    rig.send(1, started()).await;
    assert_eq!(rig.only(), first);

    rig.vms.finish_job(&first);
    settle().await;
    assert!(rig.vms.names().is_empty());
    assert_eq!(rig.vms.called("clone"), 1);
    rig.send(1, vec![JobEvent::JobCompleted(job(&first, "app"))]).await;
    assert_ne!(rig.only(), first);
}

#[tokio::test(start_paused = true)]
async fn never_exceeds_the_limit() {
    let rig = rig(2, 1);
    rig.send(50, vec![]).await;
    rig.send(50, vec![]).await;
    assert_eq!(rig.vms.names().len(), 2);
}

#[tokio::test(start_paused = true)]
async fn destroys_a_vm_that_outlives_its_job() {
    let rig = rig(1, 0);
    rig.send(1, vec![]).await;
    let vm = rig.only();
    rig.send(1, vec![JobEvent::JobStarted(job(&vm, "app"))]).await;
    rig.send(0, vec![JobEvent::JobCompleted(job(&vm, "app"))]).await;
    assert_eq!(rig.only(), vm);
    sleep(COMPLETED_GRACE).await;
    settle().await;
    assert!(rig.vms.names().is_empty());
}

#[tokio::test(start_paused = true)]
async fn starts_the_next_job_after_the_slot_is_free() {
    let rig = rig(1, 0);
    rig.send(2, vec![]).await;
    let vm = rig.only();
    rig.send(2, vec![JobEvent::JobStarted(job(&vm, "app"))]).await;
    rig.send(1, vec![JobEvent::JobCompleted(job(&vm, "app"))]).await;
    assert_eq!(rig.only(), vm);
    rig.vms.finish_job(&vm);
    settle().await;
    assert_ne!(rig.only(), vm);
}

#[tokio::test(start_paused = true)]
async fn refuses_other_repositories() {
    let rig = rig(1, 0);
    rig.send(0, vec![JobEvent::JobAvailable(job("", "evil"))]).await;
    assert!(rig.queue.acquired.lock().unwrap().is_empty());

    rig.send(1, vec![]).await;
    let vm = rig.only();
    rig.send(0, vec![JobEvent::JobStarted(job(&vm, "evil"))]).await;
    assert!(rig.vms.names().is_empty());
}

#[tokio::test(start_paused = true)]
async fn failed_acquire_reports_an_error_for_redelivery() {
    let rig = rig(1, 0);
    rig.queue.failures.store(1, SeqCst);
    let message =
        Message { events: vec![JobEvent::JobAvailable(job("", "app"))], ..Message::default() };
    assert!(rig.scaler.handle(&rig.queue, message.clone()).await.is_err());
    rig.scaler.handle(&rig.queue, message).await.unwrap();
    assert_eq!(*rig.queue.acquired.lock().unwrap(), [7]);
}

#[tokio::test(start_paused = true)]
async fn enforces_the_job_timeout() {
    let rig = rig(1, 0);
    rig.send(1, vec![]).await;
    let vm = rig.only();
    rig.send(0, vec![JobEvent::JobStarted(job(&vm, "app"))]).await;
    sleep(Duration::from_secs(7199)).await;
    assert_eq!(rig.only(), vm);
    sleep(Duration::from_secs(2)).await;
    assert!(rig.vms.names().is_empty());
}

#[tokio::test(start_paused = true)]
async fn idle_vm_expires_unless_github_says_busy() {
    let rig = rig(1, 0);
    rig.github.busy.store(true, SeqCst);
    rig.send(1, vec![]).await;
    rig.send(0, vec![]).await;
    let vm = rig.only();
    sleep(Duration::from_secs(3601)).await;
    assert_eq!(rig.only(), vm);
    rig.vms.finish_job(&vm);
    settle().await;

    rig.github.busy.store(false, SeqCst);
    rig.send(1, vec![]).await;
    rig.send(0, vec![]).await;
    assert_ne!(rig.only(), vm);
    sleep(Duration::from_secs(3601)).await;
    assert!(rig.vms.names().is_empty());
    assert_eq!(*rig.github.removed.lock().unwrap(), [2]);
}

#[tokio::test(start_paused = true)]
async fn failed_delete_keeps_the_slot() {
    let rig = rig(1, 0);
    rig.send(1, vec![]).await;
    let vm = rig.only();
    rig.vms.destroy_failures.store(2, SeqCst);
    rig.vms.crash(&vm);
    settle().await;
    rig.send(5, vec![]).await;
    assert_eq!(rig.only(), vm);
    assert_eq!(rig.vms.called("clone"), 1);

    sleep(Duration::from_secs(20)).await;
    assert_eq!(rig.vms.called("destroy"), 3);
    assert_ne!(rig.only(), vm);
}

#[tokio::test(start_paused = true)]
async fn backs_off_after_failed_starts() {
    let rig = rig(1, 0);
    rig.vms.fail_clone.store(true, SeqCst);
    for _ in 0..10 {
        rig.send(1, vec![]).await;
    }
    assert_eq!(rig.vms.called("clone"), 1);
    sleep(RETRY_BASE).await;
    rig.vms.fail_clone.store(false, SeqCst);
    rig.send(1, vec![]).await;
    rig.only();
}

#[tokio::test(start_paused = true)]
async fn backs_off_when_the_runner_exits_without_a_job() {
    let rig = rig(1, 0);
    rig.vms.fail_exec.store(true, SeqCst);
    for _ in 0..10 {
        rig.send(1, vec![]).await;
    }
    assert_eq!(rig.vms.called("clone"), 1);
    assert_eq!(*rig.github.removed.lock().unwrap(), [1]);
}

#[tokio::test(start_paused = true)]
async fn late_messages_of_a_short_job_clear_the_backoff() {
    let rig = rig(1, 0);
    rig.send(1, vec![]).await;
    let vm = rig.only();
    rig.vms.finish_job(&vm);
    settle().await;
    rig.send(1, vec![]).await;
    assert!(rig.vms.names().is_empty());
    rig.send(1, vec![JobEvent::JobStarted(job(&vm, "app"))]).await;
    assert_ne!(rig.only(), vm);
}

#[tokio::test(start_paused = true)]
async fn destroys_a_vm_that_does_not_boot() {
    let rig = rig(1, 0);
    rig.vms.never_ready.store(true, SeqCst);
    rig.send(1, vec![]).await;
    sleep(Duration::from_secs(301)).await;
    assert!(rig.vms.names().is_empty());
    assert!(rig.vms.secrets.lock().unwrap().is_empty());
}

#[tokio::test(start_paused = true)]
async fn shutdown_destroys_booting_and_running_vms() {
    let rig = rig(2, 0);
    rig.send(1, vec![]).await;
    rig.vms.never_ready.store(true, SeqCst);
    rig.send(2, vec![]).await;
    assert_eq!(rig.vms.names().len(), 2);
    rig.scaler.shutdown(Duration::from_secs(60)).await.unwrap();
    assert!(rig.vms.names().is_empty());
    rig.send(2, vec![]).await;
    assert!(rig.vms.names().is_empty());
}

#[tokio::test(start_paused = true)]
async fn shutdown_reports_vms_that_remain() {
    let rig = rig(1, 0);
    rig.send(1, vec![]).await;
    rig.vms.destroy_failures.store(1000, SeqCst);
    assert!(rig.scaler.shutdown(Duration::from_secs(60)).await.is_err());
}
