use std::sync::atomic::Ordering::SeqCst;

use tempfile::TempDir;

use super::*;
use crate::config::tests::EXAMPLE;
use crate::tart::fake::FakeVms;

fn setup() -> (TempDir, Spec) {
    let dir = tempfile::tempdir().unwrap();
    let mut spec = Spec::new(&Config::parse(EXAMPLE).unwrap()).unwrap();
    spec.runner_sha256 = hex(&Sha256::digest(b"runner"));
    fs::write(dir.path().join(format!("{}.tar.gz", spec.runner_sha256)), "runner").unwrap();
    (dir, spec)
}

#[tokio::test]
async fn bakes_once_and_replaces_old_images() {
    let (dir, mut spec) = setup();
    let vms = FakeVms::default();
    let first = ensure_image(&vms, &spec, dir.path()).await.unwrap();
    assert_eq!(ensure_image(&vms, &spec, dir.path()).await.unwrap(), first);
    assert_eq!(vms.called("clone"), 1);

    spec.scripts.push(Script { name: "a.sh".into(), content: "true".into() });
    let second = ensure_image(&vms, &spec, dir.path()).await.unwrap();
    assert_ne!(first, second);
    assert_eq!(vms.names(), [second]);
}

#[tokio::test]
async fn failed_bake_leaves_no_image() {
    let (dir, spec) = setup();
    let vms = FakeVms::default();
    vms.fail_exec.store(true, SeqCst);
    assert!(ensure_image(&vms, &spec, dir.path()).await.is_err());
    assert!(vms.names().is_empty());
}

#[tokio::test]
async fn rejects_a_changed_archive() {
    let (dir, spec) = setup();
    fs::write(dir.path().join(format!("{}.tar.gz", spec.runner_sha256)), "changed").unwrap();
    let vms = FakeVms::default();
    assert!(ensure_image(&vms, &spec, dir.path()).await.is_err());
    assert_eq!(vms.called("clone"), 0);
}

#[tokio::test]
async fn verifies_downloads() {
    use wiremock::{Mock, MockServer, ResponseTemplate, matchers::any};
    let server = MockServer::start().await;
    Mock::given(any())
        .respond_with(ResponseTemplate::new(200).set_body_string("runner"))
        .mount(&server)
        .await;
    let dir = tempfile::tempdir().unwrap();
    let good = hex(&Sha256::digest(b"runner"));
    assert!(fetch_runner(&server.uri(), &good, dir.path()).await.is_ok());
    assert!(fetch_runner(&server.uri(), &"0".repeat(64), dir.path()).await.is_err());
    assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
}

#[tokio::test]
#[ignore = "downloads the real runner archive"]
async fn downloads_the_pinned_runner() {
    let dir = tempfile::tempdir().unwrap();
    let spec = Spec::new(&Config::parse(EXAMPLE).unwrap()).unwrap();
    fetch_runner(&spec.runner_url(), &spec.runner_sha256, dir.path()).await.unwrap();
}
