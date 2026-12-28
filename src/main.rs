use std::fs::{File, TryLockError};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{Context, Result, anyhow, bail};
use tokio::signal::unix::{SignalKind, signal};
use tokio::time::{sleep, timeout};
use tokio_util::sync::CancellationToken;
use tracing::{Level, info, warn};

use crate::config::Config;
use crate::scaler::{Scaler, Settings};
use crate::scaleset::{Client, Message, Session};
use crate::tart::Tart;

mod config;
mod doctor;
mod image;
mod network;
mod scaler;
mod scaleset;
mod securefile;
mod tart;
mod verify;

const USAGE: &str = "Usage: xrunner [--config FILE] COMMAND

Commands:
  check       Check the config, the host tools and the GitHub login
  bake        Build the VM image if its inputs changed
  verify      Boot a VM and test that it cannot reach this host
  run         Run jobs until SIGINT or SIGTERM
  unregister  Delete the scale set from GitHub
";

const EPHEMERAL: [&str; 3] = [scaler::VM_PREFIX, image::BAKE_PREFIX, verify::VERIFY_PREFIX];
const SHUTDOWN_LIMIT: Duration = Duration::from_secs(150);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Action {
    Check,
    Bake,
    Verify,
    Run,
    Unregister,
}

fn parse_args(mut args: impl Iterator<Item = String>) -> Result<Option<(Action, Option<PathBuf>)>> {
    let (mut action, mut config) = (None, None);
    while let Some(arg) = args.next() {
        let next = match arg.as_str() {
            "-h" | "--help" => return Ok(None),
            "--config" => {
                config = Some(args.next().context("--config needs a file")?.into());
                continue;
            }
            "check" => Action::Check,
            "bake" => Action::Bake,
            "verify" => Action::Verify,
            "run" => Action::Run,
            "unregister" => Action::Unregister,
            other => bail!("unknown argument {other:?}\n\n{USAGE}"),
        };
        if action.replace(next).is_some() {
            bail!("only one command is allowed\n\n{USAGE}");
        }
    }
    Ok(Some((action.context(USAGE)?, config)))
}

#[tokio::main]
async fn main() -> ExitCode {
    let (action, path) = match parse_args(std::env::args().skip(1)) {
        Ok(Some(parsed)) => parsed,
        Ok(None) => {
            print!("{USAGE}");
            return ExitCode::SUCCESS;
        }
        Err(err) => {
            eprintln!("{err:#}");
            return ExitCode::from(2);
        }
    };
    match execute(action, path).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("error: {err:#}");
            ExitCode::FAILURE
        }
    }
}

async fn execute(action: Action, path: Option<PathBuf>) -> Result<()> {
    let path = path.map_or_else(|| Ok(config::default_dir()?.join("config.toml")), anyhow::Ok)?;
    let config = Config::load(&path)?;
    tracing_subscriber::fmt()
        .with_max_level(if config.debug { Level::DEBUG } else { Level::INFO })
        .with_writer(std::io::stderr)
        .with_ansi(false)
        .with_target(false)
        .init();

    if action == Action::Unregister {
        return Client::new(&config)?.unregister().await;
    }
    doctor::check(&config).await?;

    let state = config.state_dir()?;
    let (home, cache) = (state.join("tart"), state.join("cache"));
    for dir in [&state, &home, &cache] {
        securefile::private_dir(dir)?;
    }
    if action == Action::Check {
        Client::new(&config)?.check().await?;
        println!("ok");
        return Ok(());
    }

    let _lock = lock(&state)?;
    let stop = CancellationToken::new();
    let _signals =
        tokio_util::task::AbortOnDropHandle::new(tokio::spawn(watch_signals(stop.clone())?));
    let tart = Arc::new(Tart::new(&config.tools, home, config.network.clone())?);
    tart.destroy_leftovers(&EPHEMERAL).await?;

    let result = work(action, &config, &tart, &cache, &stop).await;
    let swept = tart.destroy_leftovers(&EPHEMERAL).await;
    result.and(swept)
}

async fn work(
    action: Action,
    config: &Config,
    tart: &Arc<Tart>,
    cache: &Path,
    stop: &CancellationToken,
) -> Result<()> {
    let spec = image::Spec::new(config)?;
    let prepare = async {
        let image = image::ensure_image(tart.as_ref(), &spec, cache).await?;
        if action == Action::Verify {
            let internet = !config.network.block_internet;
            verify::verify(tart.as_ref(), &image, config.vm.boot_timeout(), internet).await?;
        }
        anyhow::Ok(image)
    };
    let image = tokio::select! {
        result = prepare => result?,
        () = stop.cancelled() => return Err(anyhow!("interrupted")),
    };
    if action != Action::Run {
        println!("{image} is ready");
        return Ok(());
    }
    serve(config, tart, image, stop).await
}

async fn serve(
    config: &Config,
    tart: &Arc<Tart>,
    image: String,
    stop: &CancellationToken,
) -> Result<()> {
    let github = Arc::new(Client::new(config)?);
    let id = tokio::select! {
        result = github.register() => result?,
        () = stop.cancelled() => return Ok(()),
    };
    info!(scale_set = id, name = config.runner.name, "registered");
    let settings = Settings {
        image,
        max: config.vm.max,
        warm: config.vm.warm,
        boot_timeout: config.vm.boot_timeout(),
        idle_timeout: config.vm.idle_timeout(),
        job_timeout: config.vm.job_timeout(),
        allowed_repositories: config.github.allowed_repositories.clone(),
    };
    let scaler = Scaler::new(settings, Arc::clone(tart), Arc::clone(&github));
    keep_listening(&github, &scaler, config.vm.max, stop).await;
    info!("shutting down");
    scaler.shutdown(SHUTDOWN_LIMIT).await
}

async fn keep_listening(
    github: &Client,
    scaler: &Arc<Scaler<Tart, Client>>,
    capacity: usize,
    stop: &CancellationToken,
) {
    let owner = nix::unistd::gethostname()
        .ok()
        .and_then(|h| h.into_string().ok())
        .unwrap_or_else(|| "xrunner".to_owned());
    let mut failures = 0u32;
    loop {
        let begin = Instant::now();
        let session = tokio::select! {
            result = github.open_session(&owner) => result,
            () = stop.cancelled() => return,
        };
        let err = match session {
            Ok(session) => {
                let result = tokio::select! {
                    result = listen(&session, scaler, capacity) => result,
                    () = stop.cancelled() => Ok(()),
                };
                if let Ok(Err(err)) = timeout(Duration::from_secs(10), session.close()).await {
                    warn!("cannot close the message session: {err:#}");
                }
                match result {
                    Ok(()) => return,
                    Err(err) => err,
                }
            }
            Err(err) => err,
        };
        failures = if begin.elapsed() > Duration::from_secs(300) { 0 } else { failures + 1 };
        let wait = Duration::from_secs(5 * 2u64.pow(failures.min(6))).min(Duration::from_secs(300));
        warn!(retry_in = ?wait, "lost the message session: {err:#}");
        tokio::select! {
            () = sleep(wait) => {}
            () = stop.cancelled() => return,
        }
    }
}

async fn listen(
    session: &Session<'_>,
    scaler: &Arc<Scaler<Tart, Client>>,
    capacity: usize,
) -> Result<()> {
    let statistics = session.statistics().await;
    scaler.handle(session, Message { statistics, ..Message::default() }).await?;
    info!("waiting for jobs");
    let mut last = 0;
    loop {
        match session.next(last, capacity).await? {
            Some(message) => {
                last = message.id;
                scaler.handle(session, message).await?;
                session.acknowledge(last).await?;
            }
            None => scaler.converge(),
        }
    }
}

fn watch_signals(stop: CancellationToken) -> Result<impl Future<Output = ()>> {
    let mut interrupt = signal(SignalKind::interrupt())?;
    let mut terminate = signal(SignalKind::terminate())?;
    Ok(async move {
        tokio::select! {
            _ = interrupt.recv() => {}
            _ = terminate.recv() => {}
        }
        stop.cancel();
    })
}

fn lock(state: &Path) -> Result<File> {
    let file = securefile::create_private(&state.join("lock"))?;
    match file.try_lock() {
        Ok(()) => Ok(file),
        Err(TryLockError::WouldBlock) => bail!("another xrunner uses {}", state.display()),
        Err(TryLockError::Error(err)) => Err(err.into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(args: &[&str]) -> Result<Option<(Action, Option<PathBuf>)>> {
        parse_args(args.iter().map(|s| (*s).to_owned()))
    }

    #[test]
    fn parses_arguments() {
        assert_eq!(parse(&["run"]).unwrap(), Some((Action::Run, None)));
        assert_eq!(
            parse(&["--config", "/c", "bake"]).unwrap(),
            Some((Action::Bake, Some("/c".into())))
        );
        assert_eq!(parse(&["--help"]).unwrap(), None);
        for bad in [&["nope"][..], &[], &["run", "bake"], &["run", "--config"]] {
            assert!(parse(bad).is_err());
        }
    }

    #[test]
    fn allows_one_instance() {
        let dir = tempfile::tempdir().unwrap();
        let first = lock(dir.path()).unwrap();
        assert!(lock(dir.path()).is_err());
        drop(first);
        assert!(lock(dir.path()).is_ok());
    }
}
