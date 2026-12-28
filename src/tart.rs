use std::collections::HashMap;
use std::ffi::OsString;
use std::fs::File;
use std::future::Future;
use std::path::PathBuf;
use std::pin::pin;
use std::process::{ExitStatus, Stdio};
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use anyhow::{Context, Result, anyhow, bail, ensure};
use nix::sys::signal::{Signal, killpg};
use nix::unistd::Pid;
use secrecy::{ExposeSecret, SecretString};
use serde::Deserialize;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use tokio::process::{Child, Command};
use tokio::time::{sleep, timeout};
use tokio_util::sync::CancellationToken;
use tracing::{debug, info, warn};

use crate::config::{Network, Tools};
use crate::network;

const MAX_LINE: usize = 512;
const MAX_LOGGED: usize = 256 << 10;
const MAX_TAIL: usize = 1024;

/// Data for a guest command. Secrets go here and never into arguments, because
/// arguments are visible in the host and guest process lists.
pub enum Input {
    None,
    Secret(SecretString),
    Bytes(Vec<u8>),
    File(File),
}

pub trait Vms: Send + Sync + 'static {
    fn list(&self) -> impl Future<Output = Result<Vec<String>>> + Send;
    fn clone_vm(&self, source: &str, name: &str) -> impl Future<Output = Result<()>> + Send;
    fn resize(
        &self,
        name: &str,
        cpus: u16,
        memory_mb: u32,
    ) -> impl Future<Output = Result<()>> + Send;
    fn rename(&self, name: &str, new_name: &str) -> impl Future<Output = Result<()>> + Send;
    fn start(&self, name: &str) -> Result<CancellationToken>;
    fn wait_ready(&self, name: &str) -> impl Future<Output = Result<()>> + Send;
    fn exec(
        &self,
        name: &str,
        script: &str,
        args: &[String],
        input: Input,
    ) -> impl Future<Output = Result<String>> + Send;
    fn destroy(&self, name: &str) -> impl Future<Output = Result<()>> + Send;
}

struct Running {
    pid: Pid,
    exited: CancellationToken,
}

pub struct Tart {
    bin: PathBuf,
    home: PathBuf,
    path: OsString,
    network: Network,
    running: Mutex<HashMap<String, Running>>,
}

impl Tart {
    pub fn new(tools: &Tools, home: PathBuf, network: Network) -> Result<Self> {
        let softnet = tools.softnet.canonicalize().context("softnet")?;
        let dir = softnet.parent().context("softnet has no parent directory")?;
        let mut path = dir.as_os_str().to_owned();
        path.push(":/usr/bin:/bin:/usr/sbin:/sbin");
        Ok(Self { bin: tools.tart.clone(), home, path, network, running: Mutex::default() })
    }

    fn command<I: IntoIterator<Item = S>, S: Into<OsString>>(&self, args: I) -> Command {
        let mut cmd = Command::new(&self.bin);
        cmd.args(args.into_iter().map(Into::into))
            .env_clear()
            .env("PATH", &self.path)
            .env("TART_HOME", &self.home)
            .env("TART_NO_AUTO_PRUNE", "1")
            .env("LANG", "en_US.UTF-8")
            .current_dir("/")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .process_group(0)
            .kill_on_drop(true);
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR"] {
            if let Some(value) = std::env::var_os(key) {
                cmd.env(key, value);
            }
        }
        cmd
    }

    async fn run<const N: usize>(&self, args: [&str; N]) -> Result<String> {
        let child = self.command(args).spawn().context("start tart")?;
        drive(child, args[0], Input::None).await
    }

    fn running(&self) -> MutexGuard<'_, HashMap<String, Running>> {
        self.running.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub async fn destroy_leftovers(&self, prefixes: &[&str]) -> Result<()> {
        let mut result = Ok(());
        for name in self.list().await? {
            if prefixes.iter().any(|p| name.starts_with(p)) {
                warn!(vm = name, "removing leftover VM");
                if let Err(err) = self.destroy(&name).await {
                    result = Err(err);
                }
            }
        }
        result
    }
}

impl Vms for Tart {
    async fn list(&self) -> Result<Vec<String>> {
        #[derive(Deserialize)]
        #[serde(rename_all = "PascalCase")]
        struct Entry {
            name: String,
        }
        let run = self.command(["list", "--source", "local", "--format", "json"]).output();
        let out = timeout(Duration::from_secs(60), run).await.context("tart list")??;
        ensure!(
            out.status.success(),
            "tart list: {}",
            clean(&String::from_utf8_lossy(&out.stderr))
        );
        let entries: Vec<Entry> = serde_json::from_slice(&out.stdout).context("tart list")?;
        Ok(entries.into_iter().map(|e| e.name).collect())
    }

    async fn clone_vm(&self, source: &str, name: &str) -> Result<()> {
        self.run(["clone", source, name]).await.map(drop)
    }

    async fn resize(&self, name: &str, cpus: u16, memory_mb: u32) -> Result<()> {
        let (cpus, memory) = (cpus.to_string(), memory_mb.to_string());
        self.run(["set", name, "--cpu", &cpus, "--memory", &memory]).await.map(drop)
    }

    async fn rename(&self, name: &str, new_name: &str) -> Result<()> {
        self.run(["rename", name, new_name]).await.map(drop)
    }

    fn start(&self, name: &str) -> Result<CancellationToken> {
        let mut args: Vec<String> =
            ["run", "--no-graphics", "--no-audio", "--no-clipboard", "--no-usb-accessories"]
                .map(str::to_owned)
                .into();
        args.extend(network::softnet_args(&self.network, &network::host_addresses()?));
        args.push(name.to_owned());

        let child = self.command(args).spawn().context("start tart run")?;
        let pid = child.id().and_then(|p| i32::try_from(p).ok()).context("tart run has no PID")?;
        let exited = CancellationToken::new();
        self.running()
            .insert(name.to_owned(), Running { pid: Pid::from_raw(pid), exited: exited.clone() });

        let (guard, name) = (exited.clone().drop_guard(), name.to_owned());
        tokio::spawn(async move {
            let _guard = guard;
            let result = drive(child, "run", Input::None).await;
            debug!(vm = name, ?result, "VM process exited");
        });
        Ok(exited)
    }

    async fn wait_ready(&self, name: &str) -> Result<()> {
        loop {
            let probe = self
                .command(["exec", name, "/usr/bin/true"])
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
            if matches!(timeout(Duration::from_secs(10), probe).await, Ok(Ok(s)) if s.success()) {
                return Ok(());
            }
            sleep(Duration::from_secs(2)).await;
        }
    }

    async fn exec(
        &self,
        name: &str,
        script: &str,
        args: &[String],
        input: Input,
    ) -> Result<String> {
        let mut argv = vec!["exec".to_owned()];
        if !matches!(input, Input::None) {
            argv.push("-i".to_owned());
        }
        argv.extend([name, "/bin/zsh", "-lc", script, "xrunner"].map(str::to_owned));
        argv.extend_from_slice(args);
        let mut cmd = self.command(argv);
        if !matches!(input, Input::None) {
            cmd.stdin(Stdio::piped());
        }
        drive(cmd.spawn().context("start tart exec")?, "exec", input).await
    }

    async fn destroy(&self, name: &str) -> Result<()> {
        let work = async {
            let process = self.running().get(name).map(|r| (r.pid, r.exited.clone()));
            let exists = |names: Vec<String>| names.iter().any(|n| n == name);

            let existed = exists(self.list().await?);
            if existed && let Err(err) = self.run(["stop", "--timeout", "5", name]).await {
                debug!(vm = name, "{err:#}");
            }
            if let Some((pid, exited)) = process
                && timeout(Duration::from_secs(5), exited.cancelled()).await.is_err()
            {
                if let Err(err) = killpg(pid, Signal::SIGKILL) {
                    debug!(vm = name, %err, "kill tart run");
                }
                exited.cancelled().await;
            }
            let deleted = if existed { self.run(["delete", name]).await.map(drop) } else { Ok(()) };
            if exists(self.list().await?) {
                return Err(deleted.err().unwrap_or_else(|| anyhow!("tart did not delete it")));
            }
            self.running().remove(name);
            Ok(())
        };
        timeout(Duration::from_secs(120), work)
            .await
            .unwrap_or_else(|_| Err(anyhow!("timeout")))
            .with_context(|| format!("destroy VM {name}"))
    }
}

async fn drive(mut child: Child, op: &str, input: Input) -> Result<String> {
    let (stdin, stdout, stderr) = (child.stdin.take(), child.stdout.take(), child.stderr.take());
    let mut out = OutputLog::new(op);
    let mut err = OutputLog::new(op);
    let status = {
        let mut io = pin!(async {
            let feed = async {
                if let Some(mut stdin) = stdin
                    && let Err(err) = feed(&mut stdin, input).await
                {
                    debug!(op, %err, "command closed its input early");
                }
            };
            tokio::join!(feed, out.pump(stdout), err.pump(stderr));
        });
        let mut finished = false;
        loop {
            tokio::select! {
                () = &mut io, if !finished => finished = true,
                status = child.wait() => {
                    if !finished {
                        // A grandchild can keep the pipes open after the command exits.
                        let _ = timeout(Duration::from_secs(5), &mut io).await;
                    }
                    break status?;
                }
            }
        }
    };
    finish(op, status, out.tail(), &err.tail())
}

async fn feed(stdin: &mut tokio::process::ChildStdin, input: Input) -> std::io::Result<()> {
    match input {
        Input::None => {}
        Input::Secret(secret) => stdin.write_all(secret.expose_secret().as_bytes()).await?,
        Input::Bytes(bytes) => stdin.write_all(&bytes).await?,
        Input::File(file) => {
            tokio::io::copy(&mut tokio::fs::File::from_std(file), stdin).await?;
        }
    }
    stdin.shutdown().await
}

fn finish(op: &str, status: ExitStatus, out: String, err: &str) -> Result<String> {
    if status.success() {
        return Ok(out);
    }
    if err.is_empty() {
        bail!("tart {op}: {status}");
    }
    bail!("tart {op}: {status}: {err}")
}

struct OutputLog {
    op: String,
    line: Vec<u8>,
    tail: Vec<u8>,
    logged: usize,
}

impl OutputLog {
    fn new(op: &str) -> Self {
        Self { op: op.to_owned(), line: Vec::new(), tail: Vec::new(), logged: 0 }
    }

    async fn pump(&mut self, source: Option<impl AsyncRead + Unpin>) {
        let Some(mut source) = source else { return };
        let mut buf = vec![0; 8192];
        while let Ok(n @ 1..) = source.read(&mut buf).await {
            self.push(&buf[..n]);
        }
        self.end_line();
    }

    fn push(&mut self, bytes: &[u8]) {
        for &b in bytes {
            if b == b'\n' || b == b'\r' {
                self.end_line();
            } else if self.line.len() < MAX_LINE {
                self.line.push(b);
            }
        }
        self.tail.extend_from_slice(bytes);
        self.tail.drain(..self.tail.len().saturating_sub(MAX_TAIL));
    }

    fn end_line(&mut self) {
        let line = clean(&String::from_utf8_lossy(&self.line));
        self.line.clear();
        if line.is_empty() || self.logged >= MAX_LOGGED {
            return;
        }
        self.logged += line.len();
        if self.logged >= MAX_LOGGED {
            info!(tart = self.op, "output limit reached, the rest is dropped");
        } else {
            info!(tart = self.op, "{line}");
        }
    }

    fn tail(&self) -> String {
        clean(&String::from_utf8_lossy(&self.tail))
    }
}

fn clean(s: &str) -> String {
    let kept: String = s
        .chars()
        .map(|c| if c.is_whitespace() { ' ' } else { c })
        .filter(|c| c.is_alphanumeric() || c.is_ascii_graphic() || *c == ' ')
        .collect();
    kept.trim().to_owned()
}

#[cfg(test)]
pub mod fake;

#[cfg(test)]
mod tests {
    use std::fs;
    use std::os::unix::fs::PermissionsExt;
    use std::path::Path;

    use tempfile::TempDir;

    use super::*;

    const FAKE: &str = r#"#!/bin/bash
echo "$*" >> "$TART_HOME/argv"
env > "$TART_HOME/env"
case "$1" in
list) printf '['; sep=; for f in "$TART_HOME"/vm/*; do [ -e "$f" ] && printf '%s{"Name":"%s"}' "$sep" "${f##*/}" && sep=,; done; echo ']';;
clone) touch "$TART_HOME/vm/$3";;
run) echo $$ > "$TART_HOME/pid"; trap '' INT; while :; do sleep 0.1; done;;
stop) [ -e "$TART_HOME/ignore-stop" ] || kill -9 "$(cat "$TART_HOME/pid")";;
delete) [ -e "$TART_HOME/no-delete" ] && { echo busy >&2; exit 1; }; rm "$TART_HOME/vm/$2";;
exec) [ "$2" = -i ] && cat > "$TART_HOME/stdin"; echo hello;;
esac
"#;

    fn setup() -> (TempDir, Tart) {
        let dir = tempfile::tempdir().unwrap();
        for name in ["tart", "softnet"] {
            let path = dir.path().join(name);
            fs::write(&path, FAKE).unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
        }
        fs::create_dir(dir.path().join("vm")).unwrap();
        let tools = Tools { tart: dir.path().join("tart"), softnet: dir.path().join("softnet") };
        let tart = Tart::new(&tools, dir.path().to_owned(), Network::default()).unwrap();
        (dir, tart)
    }

    fn read(dir: &Path, name: &str) -> String {
        fs::read_to_string(dir.join(name)).unwrap()
    }

    #[tokio::test]
    async fn runs_isolated_and_destroys() {
        let (dir, tart) = setup();
        tart.clone_vm("base", "xr-1").await.unwrap();
        let exited = tart.start("xr-1").unwrap();
        while !dir.path().join("pid").exists() {
            sleep(Duration::from_millis(10)).await;
        }
        tart.destroy("xr-1").await.unwrap();
        assert!(exited.is_cancelled());
        assert!(tart.list().await.unwrap().is_empty());

        let argv = read(dir.path(), "argv");
        let run = argv.lines().find(|l| l.starts_with("run ")).unwrap();
        for flag in ["--no-graphics", "--no-audio", "--no-clipboard", "--no-usb-accessories"] {
            assert!(run.contains(flag), "{run}");
        }
        assert!(run.contains("--net-softnet-block=in 0.0.0.0/0,out @host"), "{run}");
        assert!(!run.contains("--dir"), "{run}");
    }

    #[tokio::test]
    async fn kills_a_vm_that_ignores_stop() {
        let (dir, tart) = setup();
        fs::write(dir.path().join("ignore-stop"), "").unwrap();
        tart.clone_vm("base", "xr-1").await.unwrap();
        let exited = tart.start("xr-1").unwrap();
        tart.destroy("xr-1").await.unwrap();
        assert!(exited.is_cancelled());
    }

    #[tokio::test]
    async fn reports_a_vm_that_survives_delete() {
        let (dir, tart) = setup();
        tart.clone_vm("base", "xr-1").await.unwrap();
        fs::write(dir.path().join("no-delete"), "").unwrap();
        let err = format!("{:#}", tart.destroy("xr-1").await.unwrap_err());
        assert!(err.contains("busy"), "{err}");
    }

    #[tokio::test]
    async fn sends_secrets_only_on_stdin() {
        let (dir, tart) = setup();
        let secret = "s3cret".repeat(20_000);
        let out = tart.exec("xr-1", "script", &[], Input::Secret(secret.clone().into())).await;
        assert_eq!(out.unwrap(), "hello");
        assert_eq!(read(dir.path(), "stdin"), secret);
        assert!(!read(dir.path(), "argv").contains("s3cret"));
        assert!(!read(dir.path(), "env").contains("s3cret"));
    }

    #[tokio::test]
    async fn hides_the_host_environment() {
        let (dir, tart) = setup();
        tart.list().await.unwrap();
        let env = read(dir.path(), "env");
        assert!(!env.contains("CARGO"), "{env}");
        assert!(env.contains("TART_NO_AUTO_PRUNE=1"), "{env}");
    }

    #[tokio::test]
    async fn removes_only_leftovers_with_a_known_prefix() {
        let (_dir, tart) = setup();
        for name in ["xr-1", "bake-1", "image-1"] {
            tart.clone_vm("base", name).await.unwrap();
        }
        tart.destroy_leftovers(&["xr-", "bake-"]).await.unwrap();
        assert_eq!(tart.list().await.unwrap(), ["image-1"]);
    }

    #[test]
    fn limits_and_cleans_guest_output() {
        assert_eq!(clean("a\x1b[31mb\u{202e}\u{7}\nc"), "a[31mb c");
        let mut log = OutputLog::new("exec");
        log.push(&vec![b'x'; 1 << 20]);
        assert_eq!(log.line.len(), MAX_LINE);
        assert_eq!(log.tail.len(), MAX_TAIL);
        for _ in 0..2000 {
            log.push(&[b'y'; 600]);
            log.push(b"\n");
        }
        assert!(log.logged <= MAX_LOGGED + MAX_LINE);
    }
}
