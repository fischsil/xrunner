use std::fs::{self, DirBuilder, File, Metadata, OpenOptions};
use std::io::Read;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::Path;

use anyhow::{Context, Result, anyhow, ensure};
use nix::libc;

#[derive(Clone, Copy)]
pub enum Access {
    OwnerOnly,
    OwnerWrites,
}

impl Access {
    fn forbidden_bits(self) -> u32 {
        match self {
            Self::OwnerOnly => 0o077,
            Self::OwnerWrites => 0o022,
        }
    }
}

pub fn read(path: &Path, access: Access, limit: u64) -> Result<String> {
    let shown = path.display();
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .map_err(|err| match err.raw_os_error() {
            Some(libc::ELOOP) => anyhow!("{shown}: must not be a symbolic link"),
            _ => anyhow!("open {shown}: {err}"),
        })?;
    let meta = file.metadata()?;
    ensure!(meta.is_file(), "{shown}: must be a regular file");
    check(path, &meta, access)?;
    ensure!(meta.len() <= limit, "{shown}: larger than {limit} bytes");
    let mut text = String::new();
    file.take(limit).read_to_string(&mut text).with_context(|| format!("read {shown}"))?;
    Ok(text)
}

pub fn check_dir(path: &Path, access: Access) -> Result<()> {
    let meta = fs::symlink_metadata(path).with_context(|| path.display().to_string())?;
    ensure!(meta.is_dir(), "{}: must be a directory", path.display());
    check(path, &meta, access)
}

pub fn private_dir(path: &Path) -> Result<()> {
    DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path)
        .with_context(|| format!("create {}", path.display()))?;
    check_dir(path, Access::OwnerOnly)
}

pub fn create_private(path: &Path) -> Result<File> {
    OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)
        .with_context(|| format!("create {}", path.display()))
}

fn check(path: &Path, meta: &Metadata, access: Access) -> Result<()> {
    let shown = path.display();
    ensure!(
        meta.uid() == nix::unistd::getuid().as_raw(),
        "{shown}: must be owned by the current user"
    );
    let mode = meta.mode() & 0o777;
    let bad = mode & access.forbidden_bits();
    ensure!(bad == 0, "{shown}: mode {mode:04o} is too open, remove {bad:04o}");
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::{PermissionsExt, symlink};

    use super::*;

    #[test]
    fn rejects_open_modes_links_and_large_files() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("key");
        fs::write(&path, "secret").unwrap();

        for (mode, access, ok) in [
            (0o600, Access::OwnerOnly, true),
            (0o640, Access::OwnerOnly, false),
            (0o604, Access::OwnerOnly, false),
            (0o644, Access::OwnerWrites, true),
            (0o664, Access::OwnerWrites, false),
        ] {
            fs::set_permissions(&path, fs::Permissions::from_mode(mode)).unwrap();
            assert_eq!(read(&path, access, 100).is_ok(), ok, "{mode:o}");
        }

        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();
        assert!(read(&path, Access::OwnerOnly, 3).is_err());
        let link = dir.path().join("link");
        symlink(&path, &link).unwrap();
        assert!(read(&link, Access::OwnerOnly, 100).is_err());
        assert!(read(dir.path(), Access::OwnerOnly, 100).is_err());
    }
}
