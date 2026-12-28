use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use anyhow::{Context, Result, ensure};
use tokio::process::Command;
use tokio::time::timeout;

use crate::config::Config;

type Version = (u32, u32, u32);

const MIN_MACOS: Version = (26, 0, 0);
const MIN_TART: Version = (2, 43, 0);
const MIN_SOFTNET: Version = (0, 26, 0);
const SETUID: u32 = 0o4000;

pub async fn check(config: &Config) -> Result<()> {
    ensure!(!nix::unistd::geteuid().is_root(), "do not run xrunner as root");
    require("macOS", Path::new("/usr/bin/sw_vers"), "-productVersion", MIN_MACOS).await?;
    require("tart", &config.tools.tart, "--version", MIN_TART).await?;
    require("softnet", &config.tools.softnet, "--version", MIN_SOFTNET).await?;
    check_setuid(&config.tools.softnet)
}

fn check_setuid(path: &Path) -> Result<()> {
    let real = path.canonicalize().context("softnet")?;
    let meta = real.metadata()?;
    let shown = real.display();
    ensure!(
        meta.uid() == 0 && meta.mode() & SETUID != 0,
        "softnet cannot isolate the network without root rights. Run:\n  \
         sudo chown root:wheel '{shown}' && sudo chmod 4755 '{shown}'"
    );
    ensure!(meta.mode() & 0o022 == 0, "{shown}: must not be writable by group or others");
    Ok(())
}

async fn require(name: &str, bin: &Path, flag: &str, min: Version) -> Result<()> {
    let run =
        Command::new(bin).arg(flag).env_clear().stdin(Stdio::null()).kill_on_drop(true).output();
    let out = timeout(Duration::from_secs(20), run)
        .await
        .with_context(|| format!("{name} did not answer"))?
        .with_context(|| format!("{name}: cannot run {}", bin.display()))?;
    let text = String::from_utf8_lossy(&out.stdout);
    let found = parse_version(&text).with_context(|| format!("{name}: unknown version"))?;
    ensure!(
        found >= min,
        "{name}: version {}.{}.{} is too old, {}.{}.{} or later is required",
        found.0,
        found.1,
        found.2,
        min.0,
        min.1,
        min.2
    );
    Ok(())
}

fn parse_version(text: &str) -> Option<Version> {
    let word = text.split_whitespace().find(|w| w.starts_with(|c: char| c.is_ascii_digit()))?;
    let core = word.split(['-', '+']).next()?;
    let mut parts = core.split('.').map(|p| p.parse().ok());
    Some((parts.next()??, parts.next().unwrap_or(Some(0))?, parts.next().unwrap_or(Some(0))?))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_versions() {
        assert_eq!(parse_version("2.43.0\n"), Some((2, 43, 0)));
        assert_eq!(parse_version("softnet 0.26.0-816f07a"), Some((0, 26, 0)));
        assert_eq!(parse_version("26.7"), Some((26, 7, 0)));
        assert_eq!(parse_version("softnet unknown-unknown"), None);
    }

    #[test]
    fn rejects_softnet_without_setuid() {
        assert!(check_setuid(Path::new("/bin/ls")).is_err());
    }
}
