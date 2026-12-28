use std::fs::{self, File};
use std::io::{self, Read, Seek, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{Context, Result, anyhow, ensure};
use serde::Serialize;
use sha2::{Digest, Sha256};
use tokio::time::timeout;
use tracing::{info, warn};

use crate::config::Config;
use crate::securefile::{self, Access};
use crate::tart::{Input, Vms};

pub const IMAGE_PREFIX: &str = "image-";
pub const BAKE_PREFIX: &str = "bake-";

const MAX_ARCHIVE: u64 = 1 << 30;
const SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(180);

const INSTALL_RUNNER: &str = r#"set -e
rm -rf "$HOME/actions-runner"
mkdir -m 700 "$HOME/actions-runner"
tar -xzf - -C "$HOME/actions-runner"
test -x "$HOME/actions-runner/run.sh""#;

const RUN_SCRIPT: &str = r#"set -e
f=$(mktemp)
cat > "$f"
/bin/bash "$f" < /dev/null
rm -f "$f""#;

const SHUTDOWN: &str = "sync; exec sudo -n /sbin/shutdown -h now";

#[derive(Debug, Serialize)]
pub struct Script {
    name: String,
    content: String,
}

#[derive(Debug, Serialize)]
pub struct Spec {
    base: String,
    runner_version: String,
    runner_sha256: String,
    scripts: Vec<Script>,
    cpus: u16,
    memory_mb: u32,
    #[serde(skip)]
    boot_timeout: Duration,
}

impl Spec {
    pub fn new(config: &Config) -> Result<Self> {
        Ok(Self {
            base: config.vm.base_image.clone(),
            runner_version: config.runner.version.clone(),
            runner_sha256: config.runner.sha256.clone(),
            scripts: config.vm.bake_scripts.as_deref().map_or(Ok(vec![]), load_scripts)?,
            cpus: config.vm.cpus,
            memory_mb: config.vm.memory_mb,
            boot_timeout: config.vm.boot_timeout(),
        })
    }

    fn id(&self) -> Result<String> {
        let input = serde_json::to_vec(&(INSTALL_RUNNER, RUN_SCRIPT, self))?;
        let mut id = hex(&Sha256::digest(input));
        id.truncate(16);
        Ok(id)
    }

    fn runner_url(&self) -> String {
        let v = &self.runner_version;
        format!(
            "https://github.com/actions/runner/releases/download/v{v}/actions-runner-osx-arm64-{v}.tar.gz"
        )
    }
}

fn load_scripts(dir: &Path) -> Result<Vec<Script>> {
    securefile::check_dir(dir, Access::OwnerWrites)?;
    let mut paths: Vec<PathBuf> =
        fs::read_dir(dir)?.map(|e| e.map(|e| e.path())).collect::<io::Result<_>>()?;
    paths.retain(|p| p.extension().is_some_and(|e| e == "sh"));
    paths.sort();
    paths
        .iter()
        .map(|path| {
            Ok(Script {
                name: path.file_name().unwrap_or_default().to_string_lossy().into_owned(),
                content: securefile::read(path, Access::OwnerWrites, 1 << 20)?,
            })
        })
        .collect()
}

pub async fn ensure_image(vms: &impl Vms, spec: &Spec, cache: &Path) -> Result<String> {
    let id = spec.id()?;
    let name = format!("{IMAGE_PREFIX}{id}");
    let existing = vms.list().await?;
    if existing.contains(&name) {
        return Ok(name);
    }

    info!(image = name, base = spec.base, "baking image, a new base image takes a long download");
    let archive = fetch_runner(&spec.runner_url(), &spec.runner_sha256, cache).await?;
    let draft = format!("{BAKE_PREFIX}{id}");
    if let Err(err) = bake(vms, spec, &draft, archive).await {
        if let Err(cleanup) = vms.destroy(&draft).await {
            warn!("{cleanup:#}");
        }
        return Err(err.context("bake image"));
    }
    // The final name appears only after a complete bake, so a crash cannot
    // leave a partial image that looks valid.
    vms.rename(&draft, &name).await?;
    for old in existing.iter().filter(|n| n.starts_with(IMAGE_PREFIX)) {
        info!(image = old, "removing old image");
        if let Err(err) = vms.destroy(old).await {
            warn!("{err:#}");
        }
    }
    Ok(name)
}

async fn bake(vms: &impl Vms, spec: &Spec, vm: &str, archive: File) -> Result<()> {
    vms.clone_vm(&spec.base, vm).await?;
    vms.resize(vm, spec.cpus, spec.memory_mb).await?;
    let exited = vms.start(vm)?;
    let install = async {
        timeout(spec.boot_timeout, vms.wait_ready(vm)).await.context("boot timeout")??;
        info!(version = spec.runner_version, "installing runner");
        vms.exec(vm, INSTALL_RUNNER, &[], Input::File(archive)).await.context("install runner")?;
        for script in &spec.scripts {
            info!(script = script.name, "running bake script");
            let content = Input::Bytes(script.content.clone().into_bytes());
            vms.exec(vm, RUN_SCRIPT, &[], content)
                .await
                .with_context(|| format!("bake script {}", script.name))?;
        }
        anyhow::Ok(())
    };
    tokio::select! {
        result = install => result?,
        () = exited.cancelled() => return Err(anyhow!("the VM exited during the bake")),
    }

    let off = vms.exec(vm, SHUTDOWN, &[], Input::None);
    let result = timeout(SHUTDOWN_TIMEOUT, async { tokio::join!(off, exited.cancelled()) }).await;
    ensure!(
        result.is_ok(),
        "the VM did not shut down, does the guest user have passwordless sudo?"
    );
    Ok(())
}

async fn fetch_runner(url: &str, sha256: &str, cache: &Path) -> Result<File> {
    let path = cache.join(format!("{sha256}.tar.gz"));
    if !path.exists() {
        download(url, sha256, &path).await.with_context(|| format!("download {url}"))?;
    }
    let mut file = File::open(&path)?;
    let mut hash = Sha256::new();
    let mut buf = vec![0; 1 << 20];
    loop {
        match file.read(&mut buf)? {
            0 => break,
            n => hash.update(&buf[..n]),
        }
    }
    ensure!(
        hex(&hash.finalize()) == sha256,
        "{}: content does not match its pinned sha256, delete the file",
        path.display()
    );
    file.rewind()?;
    Ok(file)
}

async fn download(url: &str, sha256: &str, path: &Path) -> Result<()> {
    let http = reqwest::Client::builder()
        .https_only(url.starts_with("https:"))
        .timeout(Duration::from_secs(1800))
        .user_agent(concat!("xrunner/", env!("CARGO_PKG_VERSION")))
        .build()?;
    let mut response = http.get(url).send().await?.error_for_status()?;
    let partial = path.with_extension("partial");
    let mut file = securefile::create_private(&partial)?;
    let mut hash = Sha256::new();
    let mut size = 0;
    while let Some(chunk) = response.chunk().await? {
        size += chunk.len() as u64;
        ensure!(size <= MAX_ARCHIVE, "the archive is too large");
        hash.update(&chunk);
        file.write_all(&chunk)?;
    }
    let got = hex(&hash.finalize());
    if got != sha256 {
        fs::remove_file(&partial)?;
        return Err(anyhow!("sha256 is {got}, the config pins {sha256}"));
    }
    fs::rename(&partial, path)?;
    Ok(())
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

#[cfg(test)]
mod tests;
