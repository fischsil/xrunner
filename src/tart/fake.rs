use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst};

use super::*;

#[derive(Default)]
pub struct FakeVms {
    pub vms: Mutex<HashMap<String, CancellationToken>>,
    pub finish: Mutex<HashMap<String, CancellationToken>>,
    pub calls: Mutex<Vec<String>>,
    pub secrets: Mutex<Vec<String>>,
    pub fail_clone: AtomicBool,
    pub fail_exec: AtomicBool,
    pub never_ready: AtomicBool,
    pub destroy_failures: AtomicUsize,
}

impl FakeVms {
    pub fn names(&self) -> Vec<String> {
        let mut names: Vec<_> = self.vms.lock().unwrap().keys().cloned().collect();
        names.sort();
        names
    }

    pub fn called(&self, prefix: &str) -> usize {
        self.calls.lock().unwrap().iter().filter(|c| c.starts_with(prefix)).count()
    }

    pub fn crash(&self, name: &str) {
        self.vms.lock().unwrap()[name].cancel();
    }

    pub fn finish_job(&self, name: &str) {
        self.finish.lock().unwrap()[name].cancel();
    }

    fn call(&self, text: String) {
        self.calls.lock().unwrap().push(text);
    }
}

impl Vms for FakeVms {
    async fn list(&self) -> Result<Vec<String>> {
        Ok(self.names())
    }

    async fn clone_vm(&self, source: &str, name: &str) -> Result<()> {
        self.call(format!("clone {source} {name}"));
        ensure!(!self.fail_clone.load(SeqCst), "no space");
        self.vms.lock().unwrap().insert(name.to_owned(), CancellationToken::new());
        Ok(())
    }

    async fn resize(&self, name: &str, cpus: u16, memory_mb: u32) -> Result<()> {
        self.call(format!("resize {name} {cpus} {memory_mb}"));
        Ok(())
    }

    async fn rename(&self, name: &str, new_name: &str) -> Result<()> {
        self.call(format!("rename {name} {new_name}"));
        let mut vms = self.vms.lock().unwrap();
        let vm = vms.remove(name).context("missing")?;
        vms.insert(new_name.to_owned(), vm);
        Ok(())
    }

    fn start(&self, name: &str) -> Result<CancellationToken> {
        self.call(format!("start {name}"));
        Ok(self.vms.lock().unwrap()[name].clone())
    }

    async fn wait_ready(&self, _: &str) -> Result<()> {
        if self.never_ready.load(SeqCst) {
            std::future::pending::<()>().await;
        }
        Ok(())
    }

    async fn exec(&self, name: &str, script: &str, _: &[String], input: Input) -> Result<String> {
        self.call(format!("exec {name} {script}"));
        ensure!(!self.fail_exec.load(SeqCst), "exit 1");
        if script.contains("shutdown") {
            self.crash(name);
        }
        if let Input::Secret(secret) = input {
            self.secrets.lock().unwrap().push(secret.expose_secret().to_owned());
            let done = CancellationToken::new();
            self.finish.lock().unwrap().insert(name.to_owned(), done.clone());
            done.cancelled().await;
        }
        Ok(String::new())
    }

    async fn destroy(&self, name: &str) -> Result<()> {
        self.call(format!("destroy {name}"));
        let failing =
            self.destroy_failures.try_update(SeqCst, SeqCst, |n| n.checked_sub(1)).is_ok();
        ensure!(!failing, "disk busy");
        if let Some(vm) = self.vms.lock().unwrap().remove(name) {
            vm.cancel();
        }
        Ok(())
    }
}
