use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{Context, Result, bail, ensure};
use ipnet::Ipv4Net;
use serde::Deserialize;
use url::Url;

use crate::securefile::{self, Access};

const MAX_MAC_VMS: usize = 2;
const MIN_PREFIX_LEN: u8 = 8;
pub const DEFAULT_GROUP: &str = "default";

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    pub github: GitHub,
    pub runner: Runner,
    pub vm: Vm,
    #[serde(default)]
    pub network: Network,
    #[serde(default)]
    pub tools: Tools,
    pub state_dir: Option<PathBuf>,
    #[serde(default)]
    pub debug: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GitHub {
    pub url: String,
    app_client_id: Option<String>,
    installation_id: Option<u64>,
    private_key_file: Option<PathBuf>,
    token_file: Option<PathBuf>,
    pub runner_group: Option<String>,
    #[serde(default)]
    pub allow_default_group: bool,
    #[serde(default)]
    pub allowed_repositories: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Runner {
    pub name: String,
    pub version: String,
    pub sha256: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Vm {
    pub base_image: String,
    pub bake_scripts: Option<PathBuf>,
    #[serde(default = "Vm::default_cpus")]
    pub cpus: u16,
    #[serde(default = "Vm::default_memory")]
    pub memory_mb: u32,
    #[serde(default = "Vm::default_max")]
    pub max: usize,
    #[serde(default)]
    pub warm: usize,
    #[serde(default = "Vm::default_boot")]
    boot_timeout_secs: u64,
    #[serde(default = "Vm::default_idle")]
    idle_timeout_mins: u64,
    #[serde(default = "Vm::default_job")]
    job_timeout_mins: u64,
}

impl Vm {
    fn default_cpus() -> u16 {
        4
    }
    fn default_memory() -> u32 {
        8192
    }
    fn default_max() -> usize {
        1
    }
    fn default_boot() -> u64 {
        300
    }
    fn default_idle() -> u64 {
        60
    }
    fn default_job() -> u64 {
        360
    }
    pub fn boot_timeout(&self) -> Duration {
        Duration::from_secs(self.boot_timeout_secs)
    }
    pub fn idle_timeout(&self) -> Duration {
        Duration::from_secs(self.idle_timeout_mins * 60)
    }
    pub fn job_timeout(&self) -> Duration {
        Duration::from_secs(self.job_timeout_mins * 60)
    }
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Network {
    #[serde(default)]
    pub allow: Vec<Ipv4Net>,
    #[serde(default)]
    pub block_internet: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields, default)]
pub struct Tools {
    pub tart: PathBuf,
    pub softnet: PathBuf,
}

impl Default for Tools {
    fn default() -> Self {
        Self { tart: "/opt/homebrew/bin/tart".into(), softnet: "/opt/homebrew/bin/softnet".into() }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Target {
    pub url: Url,
    pub owner: String,
    pub repo: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Auth {
    App { client_id: String, installation_id: u64, key_file: PathBuf },
    Token { file: PathBuf },
}

pub fn default_dir() -> Result<PathBuf> {
    let home = std::env::home_dir().context("the home directory is unknown")?;
    Ok(home.join("Library/Application Support/xrunner"))
}

impl Config {
    pub fn load(path: &Path) -> Result<Self> {
        let text = securefile::read(path, Access::OwnerWrites, 1 << 20)?;
        Self::parse(&text).with_context(|| path.display().to_string())
    }

    pub fn parse(text: &str) -> Result<Self> {
        let config: Self = toml::from_str(text)?;
        config.validate()?;
        Ok(config)
    }

    pub fn state_dir(&self) -> Result<PathBuf> {
        self.state_dir.clone().map_or_else(default_dir, Ok)
    }

    fn validate(&self) -> Result<()> {
        self.github.validate()?;
        self.runner.validate()?;
        self.vm.validate()?;
        self.network.validate()?;
        ensure!(self.tools.tart.is_absolute(), "tools.tart: must be an absolute path");
        ensure!(
            self.tools.softnet.is_absolute() && self.tools.softnet.ends_with("softnet"),
            "tools.softnet: must be an absolute path to a file named softnet"
        );
        ensure!(
            self.state_dir.as_ref().is_none_or(|p| p.is_absolute()),
            "state_dir: must be an absolute path"
        );
        Ok(())
    }
}

impl GitHub {
    fn validate(&self) -> Result<()> {
        let target = self.target()?;
        self.auth()?;
        match (&target.repo, &self.runner_group) {
            (Some(_), Some(_)) => {
                bail!("github.runner_group: only valid for an organization URL")
            }
            (None, None) => bail!("github.runner_group: required for an organization URL"),
            (None, Some(g)) if g.eq_ignore_ascii_case(DEFAULT_GROUP) => ensure!(
                self.allow_default_group,
                "github.runner_group: every repository can use the default group, \
                 set allow_default_group = true to accept that"
            ),
            _ => {}
        }
        for name in &self.allowed_repositories {
            let valid = name
                .split_once('/')
                .is_some_and(|(o, r)| o.eq_ignore_ascii_case(&target.owner) && is_name(r));
            ensure!(
                valid,
                "github.allowed_repositories: {name:?} must be \"{}/<repository>\"",
                target.owner
            );
        }
        Ok(())
    }

    pub fn auth(&self) -> Result<Auth> {
        let app = (&self.app_client_id, self.installation_id, &self.private_key_file);
        match (app, &self.token_file) {
            ((None, None, None), Some(file)) => {
                ensure!(file.is_absolute(), "github.token_file: must be an absolute path");
                Ok(Auth::Token { file: file.clone() })
            }
            ((Some(client_id), Some(installation_id), Some(key_file)), None) => {
                ensure!(!client_id.is_empty(), "github.app_client_id: must not be empty");
                ensure!(installation_id > 0, "github.installation_id: must be positive");
                ensure!(
                    key_file.is_absolute(),
                    "github.private_key_file: must be an absolute path"
                );
                Ok(Auth::App {
                    client_id: client_id.clone(),
                    installation_id,
                    key_file: key_file.clone(),
                })
            }
            _ => bail!(
                "github: set either token_file, or all of app_client_id, installation_id \
                 and private_key_file"
            ),
        }
    }

    pub fn target(&self) -> Result<Target> {
        let url = Url::parse(&self.url).context("github.url")?;
        ensure!(
            url.scheme() == "https"
                && url.host_str().is_some()
                && url.username().is_empty()
                && url.password().is_none()
                && url.query().is_none()
                && url.fragment().is_none(),
            "github.url: must be a plain https URL"
        );
        let path = url.path().trim_matches('/').to_owned();
        let parts: Vec<&str> = path.split('/').collect();
        let (owner, repo) = match parts[..] {
            [owner] if is_name(owner) => (owner, None),
            [owner, repo]
                if is_name(owner)
                    && is_name(repo)
                    && !owner.eq_ignore_ascii_case("enterprises") =>
            {
                (owner, Some(repo.to_owned()))
            }
            _ => bail!("github.url: must point to one organization or one repository"),
        };
        Ok(Target { owner: owner.to_owned(), repo, url })
    }
}

impl Runner {
    fn validate(&self) -> Result<()> {
        ensure!(
            is_name(&self.name) && self.name.len() <= 63,
            "runner.name: use letters, digits, '.', '_' and '-'"
        );
        let numeric = |p: &str| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit());
        ensure!(
            self.version.split('.').count() == 3 && self.version.split('.').all(numeric),
            "runner.version: must look like 2.339.1"
        );
        ensure!(is_sha256(&self.sha256), "runner.sha256: must be 64 lowercase hex digits");
        Ok(())
    }
}

impl Vm {
    fn validate(&self) -> Result<()> {
        let pinned = self.base_image.split_once("@sha256:").is_some_and(|(name, digest)| {
            is_sha256(digest)
                && name.contains('/')
                && name.starts_with(|c: char| c.is_ascii_alphanumeric())
                && name.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-/:".contains(&b))
        });
        ensure!(pinned, "vm.base_image: must be pinned as registry/name@sha256:<digest>");
        ensure!(
            (1..=MAX_MAC_VMS).contains(&self.max),
            "vm.max: must be 1 or {MAX_MAC_VMS}, macOS runs at most {MAX_MAC_VMS} macOS VMs"
        );
        ensure!(self.warm <= self.max, "vm.warm: must not exceed vm.max");
        ensure!(self.cpus > 0, "vm.cpus: must be positive");
        ensure!(self.memory_mb >= 4096, "vm.memory_mb: must be at least 4096");
        for (name, value, limit) in [
            ("boot_timeout_secs", self.boot_timeout_secs, 3600),
            ("idle_timeout_mins", self.idle_timeout_mins, 7 * 24 * 60),
            ("job_timeout_mins", self.job_timeout_mins, 5 * 24 * 60),
        ] {
            ensure!((1..=limit).contains(&value), "vm.{name}: must be between 1 and {limit}");
        }
        ensure!(
            self.bake_scripts.as_ref().is_none_or(|p| p.is_absolute()),
            "vm.bake_scripts: must be an absolute path"
        );
        Ok(())
    }
}

impl Network {
    fn validate(&self) -> Result<()> {
        for net in &self.allow {
            ensure!(*net == net.trunc(), "network.allow: {net} has host bits, use {}", net.trunc());
            ensure!(
                net.prefix_len() >= MIN_PREFIX_LEN,
                "network.allow: {net} is wider than /{MIN_PREFIX_LEN}"
            );
        }
        ensure!(
            !self.block_internet || !self.allow.is_empty(),
            "network.block_internet: needs network.allow entries that include GitHub"
        );
        Ok(())
    }
}

fn is_name(s: &str) -> bool {
    s.starts_with(|c: char| c.is_ascii_alphanumeric() || c == '.' || c == '_')
        && s.bytes().all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
        && !s.bytes().all(|b| b == b'.')
}

fn is_sha256(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

#[cfg(test)]
pub mod tests {
    use super::*;

    pub const EXAMPLE: &str = include_str!("../config.example.toml");

    #[test]
    fn example_is_valid() {
        let c = Config::parse(EXAMPLE).unwrap();
        assert_eq!(c.vm.max, 1);
        assert_eq!(c.github.target().unwrap().owner, "your-org");
    }

    pub fn token_example(file: &str) -> String {
        let start = EXAMPLE.find("app_client_id").unwrap();
        let end = EXAMPLE.find("# Give this group").unwrap();
        format!("{}token_file = {file:?}\n{}", &EXAMPLE[..start], &EXAMPLE[end..])
    }

    #[test]
    fn accepts_a_token_file() {
        let auth = |file| Config::parse(&token_example(file)).map(|c| c.github.auth().unwrap());
        assert_eq!(auth("/t").unwrap(), Auth::Token { file: "/t".into() });
        assert!(auth("relative").is_err());
    }

    #[test]
    fn rejects_unsafe_settings() {
        for (from, to, want) in [
            ("https://github.com/your-org", "http://github.com/your-org", "https"),
            ("https://github.com/your-org", "https://u:p@github.com/your-org", "https"),
            ("https://github.com/your-org", "https://github.com/enterprises/x", "organization"),
            ("https://github.com/your-org", "https://github.com/..%2fx", "organization"),
            ("installation_id = 12345678", "", "set either token_file"),
            ("installation_id = 12345678", "installation_id = 1\ntoken_file = \"/t\"", "either"),
            ("runner_group = \"macos\"", "", "runner_group"),
            ("runner_group = \"macos\"", "runner_group = \"Default\"", "allow_default_group"),
            (
                "runner_group = \"macos\"",
                "runner_group = \"macos\"\ntoken = \"x\"",
                "unknown field",
            ),
            ("macos-tahoe-base@sha256:", "macos-tahoe-base:latest#", "pinned"),
            ("max = 1", "max = 3", "vm.max"),
            ("max = 1", "max = 1\nwarm = 2", "vm.warm"),
            ("allow = []", "allow = [\"0.0.0.0/0\"]", "wider"),
            ("allow = []", "allow = [\"10.0.0.1/8\"]", "host bits"),
            ("allow = []", "block_internet = true", "block_internet"),
            ("your-org/app", "other/app", "allowed_repositories"),
        ] {
            assert!(EXAMPLE.contains(from), "{from}");
            let err = format!("{:#}", Config::parse(&EXAMPLE.replace(from, to)).unwrap_err());
            assert!(err.contains(want), "{to}: {err}");
        }
    }
}
