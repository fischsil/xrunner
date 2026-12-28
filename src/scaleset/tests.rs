use std::process::Command;
use std::sync::LazyLock;

use serde_json::Value;
use wiremock::matchers::{body_partial_json, header, method, path, query_param};
use wiremock::{Mock, MockServer, Request, ResponseTemplate};

use super::*;
use crate::config::tests::EXAMPLE;

static PEM: LazyLock<Vec<u8>> = LazyLock::new(|| {
    let out = Command::new("/usr/bin/openssl").args(["genrsa", "2048"]).output().unwrap();
    assert!(out.status.success());
    out.stdout
});

fn jwt(expires: u64) -> String {
    let key = EncodingKey::from_secret(b"test").unwrap();
    jsonwebtoken::encode(&Header::default(), &json!({"exp": expires}), &key).unwrap()
}

fn answer(status: u16, body: Value) -> ResponseTemplate {
    ResponseTemplate::new(status).set_body_json(body)
}

async fn setup() -> (MockServer, Client, String) {
    let server = MockServer::start().await;
    let admin = jwt(unix_now() + 3600);
    for (route, auth, status, body) in [
        ("/app/installations/12345678/access_tokens", None, 201, json!({"token": "inst"})),
        (
            "/orgs/your-org/actions/runners/registration-token",
            Some("Bearer inst"),
            201,
            json!({"token": "reg"}),
        ),
        (
            "/actions/runner-registration",
            Some("RemoteAuth reg"),
            200,
            json!({"url": format!("{}/tenant/", server.uri()), "token": admin}),
        ),
    ] {
        let mut mock = Mock::given(method("POST")).and(path(route));
        if let Some(auth) = auth {
            mock = mock.and(header("Authorization", auth));
        }
        mock.respond_with(answer(status, body)).expect(0..=1).mount(&server).await;
    }
    Mock::given(method("GET"))
        .and(path("/tenant/_apis/runtime/runnergroups/"))
        .and(query_param("groupName", "macos"))
        .respond_with(answer(200, json!({"count": 1, "value": [{"id": 5}]})))
        .mount(&server)
        .await;

    let config = Config::parse(EXAMPLE).unwrap();
    let credentials = Credentials::App {
        client_id: "id".into(),
        installation_id: 12345678,
        key: EncodingKey::from_rsa_pem(&PEM).unwrap(),
    };
    let target = config.github.target().unwrap();
    let mut client = Client::with_api(&config, credentials, target, server.uri(), false).unwrap();
    client.retry_base = Duration::from_millis(1);
    (server, client, format!("Bearer {admin}"))
}

fn set_route(verb: &str, suffix: &str) -> wiremock::MockBuilder {
    Mock::given(method(verb)).and(path(format!("/tenant/{SCALE_SETS}{suffix}")))
}

async fn register(server: &MockServer, client: &Client) {
    set_route("GET", "")
        .respond_with(answer(200, json!({"count": 0, "value": null})))
        .mount(server)
        .await;
    set_route("POST", "")
        .and(body_partial_json(json!({
            "name": "mac-vm",
            "runnerGroupId": 5,
            "labels": [{"type": "System", "name": "mac-vm"}],
            "RunnerSetting": {"disableUpdate": true},
        })))
        .respond_with(answer(200, json!({"id": 9})))
        .mount(server)
        .await;
    assert_eq!(client.register().await.unwrap(), 9);
}

async fn open<'a>(server: &MockServer, client: &'a Client) -> Session<'a> {
    let session = json!({
        "sessionId": "s1",
        "messageQueueUrl": format!("{}/queue?sig=x", server.uri()),
        "messageQueueAccessToken": "q1",
        "statistics": {"totalAssignedJobs": 3},
    });
    set_route("POST", "/9/sessions")
        .and(body_partial_json(json!({"ownerName": "host"})))
        .respond_with(answer(200, session))
        .mount(server)
        .await;
    client.open_session("host").await.unwrap()
}

#[tokio::test]
async fn registers_a_new_scale_set_with_one_login() {
    let (server, client, admin) = setup().await;
    register(&server, &client).await;
    let requests = server.received_requests().await.unwrap();
    let service: Vec<&Request> =
        requests.iter().filter(|r| r.url.path().starts_with("/tenant/")).collect();
    assert_eq!(service.len(), 3);
    for r in service {
        assert_eq!(r.headers["authorization"], admin.as_str());
        assert!(r.url.query().unwrap().contains("api-version=6.0-preview"));
    }
}

#[tokio::test]
async fn updates_an_existing_scale_set() {
    let (server, client, _) = setup().await;
    set_route("GET", "")
        .and(query_param("runnerGroupId", "5"))
        .and(query_param("name", "mac-vm"))
        .respond_with(answer(200, json!({"count": 1, "value": [{"id": 4}]})))
        .mount(&server)
        .await;
    set_route("PATCH", "/4").respond_with(answer(200, json!({"id": 4}))).mount(&server).await;
    assert_eq!(client.register().await.unwrap(), 4);
}

#[tokio::test]
async fn reads_messages_and_acknowledges() {
    let (server, client, _) = setup().await;
    register(&server, &client).await;
    let session = open(&server, &client).await;
    assert_eq!(session.statistics().await.unwrap().total_assigned_jobs, 3);

    let events = json!([
        {"messageType": "JobAvailable", "runnerRequestId": 11, "ownerName": "o", "repositoryName": "r"},
        {"messageType": "JobAssigned", "runnerRequestId": 12},
        {"messageType": "JobStarted", "runnerName": "xr-1", "runnerId": 2, "result": null},
        {"messageType": "JobCompleted", "runnerName": "xr-1", "result": "succeeded"},
        {"messageType": "SomethingNew"},
    ]);
    let body = json!({
        "messageId": 8,
        "messageType": "RunnerScaleSetJobMessages",
        "body": events.to_string(),
        "statistics": {"totalAssignedJobs": 1},
    });
    Mock::given(method("GET"))
        .and(path("/queue"))
        .and(query_param("sig", "x"))
        .and(query_param("lastMessageId", "7"))
        .and(header("Authorization", "Bearer q1"))
        .and(header("X-ScaleSetMaxCapacity", "2"))
        .respond_with(answer(200, body))
        .mount(&server)
        .await;
    let message = session.next(7, 2).await.unwrap().unwrap();
    assert_eq!((message.id, message.statistics.unwrap().total_assigned_jobs), (8, 1));
    assert!(matches!(
        &message.events[..],
        [JobEvent::JobAvailable(a), JobEvent::Other, JobEvent::JobStarted(s), JobEvent::JobCompleted(c), JobEvent::Other]
            if a.runner_request_id == 11 && s.runner_name == "xr-1" && c.result == "succeeded"
    ));

    Mock::given(method("DELETE"))
        .and(path("/queue/8"))
        .and(query_param("sig", "x"))
        .respond_with(ResponseTemplate::new(204))
        .expect(1)
        .mount(&server)
        .await;
    session.acknowledge(8).await.unwrap();
}

#[tokio::test]
async fn refreshes_an_expired_session_once() {
    let (server, client, _) = setup().await;
    register(&server, &client).await;
    let session = open(&server, &client).await;
    Mock::given(path("/queue"))
        .and(header("Authorization", "Bearer q1"))
        .respond_with(ResponseTemplate::new(401))
        .expect(1)
        .mount(&server)
        .await;
    Mock::given(path("/queue"))
        .and(header("Authorization", "Bearer q2"))
        .respond_with(ResponseTemplate::new(202))
        .expect(2)
        .mount(&server)
        .await;
    let refreshed = json!({
        "sessionId": "s1",
        "messageQueueUrl": format!("{}/queue", server.uri()),
        "messageQueueAccessToken": "q2",
    });
    set_route("PATCH", "/9/sessions/s1")
        .respond_with(answer(200, refreshed))
        .expect(1)
        .mount(&server)
        .await;
    assert!(session.next(0, 1).await.unwrap().is_none());
    assert!(session.next(0, 1).await.unwrap().is_none());
}

#[tokio::test]
async fn acquires_jobs_with_the_queue_token() {
    let (server, client, _) = setup().await;
    register(&server, &client).await;
    let session = open(&server, &client).await;
    set_route("POST", "/9/acquirejobs")
        .and(header("Authorization", "Bearer q1"))
        .and(wiremock::matchers::body_json(json!([11, 12])))
        .respond_with(answer(200, json!({"count": 2, "value": [11, 12]})))
        .expect(1)
        .mount(&server)
        .await;
    session.acquire(&[11, 12]).await.unwrap();
}

#[tokio::test]
async fn creates_and_removes_runners() {
    let (server, client, _) = setup().await;
    register(&server, &client).await;
    set_route("POST", "/9/generatejitconfig")
        .and(body_partial_json(json!({"name": "xr-1"})))
        .respond_with(answer(200, json!({"runner": {"id": 3}, "encodedJITConfig": "abc"})))
        .mount(&server)
        .await;
    let runner = client.create_runner("xr-1").await.unwrap();
    assert_eq!((runner.id, runner.config.expose_secret()), (3, "abc"));

    for (id, status, exception, want) in [
        (1, 204, "", Some(Removal::Removed)),
        (2, 404, "AgentNotFoundException", Some(Removal::Removed)),
        (3, 400, "JobStillRunningException", Some(Removal::Busy)),
        (4, 403, "", None),
    ] {
        Mock::given(method("DELETE"))
            .and(path(format!("/tenant/{RUNNERS}/{id}")))
            .respond_with(answer(status, json!({"typeName": exception, "message": "m"})))
            .mount(&server)
            .await;
        assert_eq!(client.remove_runner(id).await.ok(), want);
    }
}

#[tokio::test]
async fn retries_only_temporary_errors() {
    for (status, calls) in [(503, 5), (429, 5), (403, 1), (501, 1)] {
        let (server, client, _) = setup().await;
        set_route("GET", "")
            .respond_with(ResponseTemplate::new(status))
            .expect(calls)
            .mount(&server)
            .await;
        let err = client.check().await.unwrap_err();
        assert!(err.to_string().contains(&status.to_string()), "{err}");
    }
}

#[tokio::test]
async fn does_not_follow_redirects_or_leak_tokens() {
    let (server, client, admin) = setup().await;
    set_route("GET", "")
        .respond_with(ResponseTemplate::new(302).insert_header("Location", "/stolen"))
        .mount(&server)
        .await;
    let err = format!("{:?}", client.check().await.unwrap_err());
    let requests = server.received_requests().await.unwrap();
    assert!(requests.iter().all(|r| r.url.path() != "/stolen"));

    set_route("POST", "/9/generatejitconfig")
        .respond_with(answer(
            200,
            json!({"encodedJITConfig": "jit-secret", "runner": "jit-secret"}),
        ))
        .mount(&server)
        .await;
    *client.scale_set.lock().await = Some(9);
    let jit = client.create_runner("xr-1").await.err().unwrap();
    for text in [err, format!("{jit:?}")] {
        assert!(!text.contains("jit-secret") && !text.contains(&admin[7..]), "{text}");
    }
}

#[test]
fn finds_the_api_host() {
    for (url, want) in [
        ("https://github.com/o", "https://api.github.com"),
        ("https://acme.ghe.com/o", "https://api.acme.ghe.com"),
        ("https://git.example.com:8443/o", "https://git.example.com:8443/api/v3"),
    ] {
        assert_eq!(api_base(&Url::parse(url).unwrap()).unwrap(), want);
    }
}

fn write_token(path: &Path, text: &str) {
    use std::io::Write;
    securefile::create_private(path).unwrap().write_all(text.as_bytes()).unwrap();
}

#[tokio::test]
async fn logs_in_with_a_token_and_rereads_it() {
    let (server, mut client, _) = setup().await;
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("token");
    write_token(&file, "github_pat_old\n");
    client.credentials = Credentials::load(Auth::Token { file: file.clone() }).unwrap();
    write_token(&file, "github_pat_new\n");
    Mock::given(path("/orgs/your-org/actions/runners/registration-token"))
        .and(header("Authorization", "Bearer github_pat_new"))
        .respond_with(answer(201, json!({"token": "reg"})))
        .expect(1)
        .mount(&server)
        .await;
    client.admin().await.unwrap();
    let requests = server.received_requests().await.unwrap();
    assert!(requests.iter().all(|r| !r.url.path().starts_with("/app/")));
}

#[test]
fn rejects_unsafe_tokens_without_showing_them() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("token");
    for bad in ["ghp_classic", "gho_cli", "github_pat_a\ngithub_pat_b", ""] {
        write_token(&file, bad);
        let err = format!("{:?}", read_token(&file).unwrap_err());
        assert!(bad.is_empty() || !err.contains(bad), "{err}");
    }
    write_token(&file, "github_pat_ok");
    assert!(read_token(&file).is_ok());
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert!(read_token(&file).is_err());
}
