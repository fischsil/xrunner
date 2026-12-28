//! The wire format follows <https://github.com/actions/scaleset> v0.5.0 (MIT).

use std::fmt;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, bail, ensure};
use jsonwebtoken::{Algorithm, EncodingKey, Header};
use reqwest::header::{AUTHORIZATION, CONTENT_TYPE, RETRY_AFTER};
use reqwest::{Method, RequestBuilder, StatusCode, redirect};
use secrecy::{ExposeSecret, SecretString};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::json;
use tokio::sync::Mutex;
use tokio::time::sleep;
use tracing::debug;
use url::Url;

use crate::config::{Auth, Config, DEFAULT_GROUP, Target};
use crate::securefile::{self, Access};

const SCALE_SETS: &str = "_apis/runtime/runnerscalesets";
const RUNNERS: &str = "_apis/distributedtask/pools/0/agents";
const GROUPS: &str = "_apis/runtime/runnergroups/";
const API_VERSION: &str = "6.0-preview";
const TOKEN_PREFIX: &str = "github_pat_";
const DEFAULT_GROUP_ID: i64 = 1;
const MAX_BODY: usize = 16 << 20;
const MAX_RETRIES: u32 = 4;
const MAX_RETRY_WAIT: Duration = Duration::from_secs(120);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(60);
const POLL_TIMEOUT: Duration = Duration::from_secs(120);

#[derive(Debug)]
pub struct ApiError {
    pub status: StatusCode,
    exception: String,
    message: String,
}

impl fmt::Display for ApiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "GitHub answered {}", self.status)?;
        for part in [&self.exception, &self.message] {
            if !part.is_empty() {
                write!(f, ": {}", part.escape_debug())?;
            }
        }
        Ok(())
    }
}

impl std::error::Error for ApiError {}

fn is_status(err: &anyhow::Error, status: StatusCode) -> bool {
    err.downcast_ref::<ApiError>().is_some_and(|e| e.status == status)
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Statistics {
    pub total_assigned_jobs: usize,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Job {
    pub runner_request_id: i64,
    pub repository_name: String,
    pub owner_name: String,
    pub job_id: String,
    pub job_workflow_ref: String,
    pub workflow_run_id: i64,
    pub event_name: String,
    pub runner_name: String,
    pub result: String,
}

impl Job {
    pub fn repository(&self) -> String {
        format!("{}/{}", self.owner_name, self.repository_name)
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(tag = "messageType")]
pub enum JobEvent {
    JobAvailable(Job),
    JobStarted(Job),
    JobCompleted(Job),
    #[serde(other)]
    Other,
}

#[derive(Debug, Clone, Default)]
pub struct Message {
    pub id: i64,
    pub statistics: Option<Statistics>,
    pub events: Vec<JobEvent>,
}

impl Message {
    fn parse(body: &[u8]) -> Result<Self> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Envelope {
            message_id: i64,
            message_type: String,
            #[serde(default)]
            body: Option<String>,
            #[serde(default)]
            statistics: Option<Statistics>,
        }
        let envelope: Envelope = serde_json::from_slice(body)?;
        ensure!(
            envelope.message_type == "RunnerScaleSetJobMessages",
            "unsupported message type {:?}",
            envelope.message_type
        );
        let events = match envelope.body.as_deref() {
            None | Some("") => Vec::new(),
            Some(text) => serde_json::from_str::<Vec<serde_json::Map<_, _>>>(text)?
                .into_iter()
                .map(|mut fields| {
                    fields.retain(|_, value: &mut serde_json::Value| !value.is_null());
                    serde_json::from_value(fields.into()).context("job message")
                })
                .collect::<Result<_>>()?,
        };
        Ok(Self { id: envelope.message_id, statistics: envelope.statistics, events })
    }
}

pub struct JitRunner {
    pub id: i64,
    pub config: SecretString,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Removal {
    Removed,
    Busy,
}

pub trait RunnerApi: Send + Sync + 'static {
    fn create_runner(&self, name: &str) -> impl Future<Output = Result<JitRunner>> + Send;
    fn remove_runner(&self, id: i64) -> impl Future<Output = Result<Removal>> + Send;
}

pub trait JobQueue {
    async fn acquire(&self, request_ids: &[i64]) -> Result<()>;
}

#[derive(Clone)]
struct Admin {
    url: String,
    token: SecretString,
    expires: u64,
}

enum Credentials {
    App { client_id: String, installation_id: u64, key: EncodingKey },
    Token { file: PathBuf },
}

impl Credentials {
    fn load(auth: Auth) -> Result<Self> {
        match auth {
            Auth::App { client_id, installation_id, key_file } => {
                let pem = SecretString::from(
                    securefile::read(&key_file, Access::OwnerOnly, 64 << 10)
                        .context("GitHub App private key")?,
                );
                let key = EncodingKey::from_rsa_pem(pem.expose_secret().as_bytes())
                    .context("GitHub App private key")?;
                Ok(Self::App { client_id, installation_id, key })
            }
            Auth::Token { file } => {
                read_token(&file)?;
                Ok(Self::Token { file })
            }
        }
    }
}

// The file is read again for each login, so a new token works without a restart.
fn read_token(file: &Path) -> Result<SecretString> {
    let text = SecretString::from(
        securefile::read(file, Access::OwnerOnly, 4096).context("GitHub token")?,
    );
    let token = text.expose_secret().trim();
    ensure!(
        token.starts_with(TOKEN_PREFIX)
            && token.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_'),
        "GitHub token: {} must contain one fine-grained token ({TOKEN_PREFIX}...)",
        file.display()
    );
    Ok(token.into())
}

fn app_jwt(client_id: &str, key: &EncodingKey) -> Result<SecretString> {
    #[derive(Serialize)]
    struct Claims<'a> {
        iss: &'a str,
        iat: u64,
        exp: u64,
    }
    let iat = unix_now().saturating_sub(60);
    let claims = Claims { iss: client_id, iat, exp: iat + 540 };
    let jwt = jsonwebtoken::encode(&Header::new(Algorithm::RS256), &claims, key)
        .context("sign the GitHub App token")?;
    Ok(jwt.into())
}

pub struct Client {
    http: reqwest::Client,
    api: String,
    target: Target,
    runner_group: Option<String>,
    credentials: Credentials,
    scale_set_name: String,
    scale_set: Mutex<Option<i64>>,
    admin: Mutex<Option<Admin>>,
    retry_base: Duration,
}

#[derive(Debug, Deserialize)]
struct List<T> {
    value: Option<Vec<T>>,
}

#[derive(Debug, Deserialize)]
struct Id {
    id: i64,
}

#[derive(Debug, Deserialize)]
struct Token {
    token: SecretString,
}

struct Reply {
    status: StatusCode,
    body: Vec<u8>,
}

impl Reply {
    fn expect(self, status: StatusCode) -> Result<Self> {
        if self.status == status { Ok(self) } else { Err(self.error().into()) }
    }

    fn expect_success(self) -> Result<Self> {
        if self.status.is_success() { Ok(self) } else { Err(self.error().into()) }
    }

    fn json<T: DeserializeOwned>(&self) -> Result<T> {
        // The serde error is dropped on purpose, it can quote a token from the body.
        serde_json::from_slice(&self.body).ok().context("GitHub sent an unexpected response body")
    }

    fn error(&self) -> ApiError {
        #[derive(Default, Deserialize)]
        #[serde(default)]
        struct Exception {
            #[serde(rename = "typeName")]
            type_name: String,
            message: String,
        }
        let e: Exception = if self.status.is_success() {
            Exception::default()
        } else {
            let body = self.body.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&self.body);
            serde_json::from_slice(body).unwrap_or_default()
        };
        let short = |s: String| s.chars().take(300).collect();
        ApiError { status: self.status, exception: short(e.type_name), message: short(e.message) }
    }
}

impl Client {
    pub fn new(config: &Config) -> Result<Self> {
        let credentials = Credentials::load(config.github.auth()?)?;
        let target = config.github.target()?;
        let api = api_base(&target.url)?;
        Self::with_api(config, credentials, target, api, true)
    }

    fn with_api(
        config: &Config,
        credentials: Credentials,
        target: Target,
        api: String,
        https_only: bool,
    ) -> Result<Self> {
        let http = reqwest::Client::builder()
            .https_only(https_only)
            .redirect(redirect::Policy::none())
            .connect_timeout(Duration::from_secs(30))
            .user_agent(concat!("xrunner/", env!("CARGO_PKG_VERSION")))
            .build()?;
        Ok(Self {
            http,
            api,
            target,
            runner_group: config.github.runner_group.clone(),
            credentials,
            scale_set_name: config.runner.name.clone(),
            scale_set: Mutex::new(None),
            admin: Mutex::new(None),
            retry_base: Duration::from_secs(1),
        })
    }

    async fn send(&self, request: RequestBuilder, retry_auth: bool) -> Result<Reply> {
        let mut attempt = 0;
        loop {
            let this = request.try_clone().context("request cannot be repeated")?;
            let result = receive(this).await;
            let (retry, hint) = match &result {
                Ok((reply, hint)) => (should_retry(reply.status, retry_auth), *hint),
                Err(err) => (!err.is_builder(), None),
            };
            let wait = hint.unwrap_or(self.retry_base * 2u32.pow(attempt));
            if !retry || attempt == MAX_RETRIES || wait > MAX_RETRY_WAIT {
                return result.map(|(reply, _)| reply).map_err(|e| {
                    anyhow::Error::from(e.without_url()).context("request to GitHub")
                });
            }
            debug!(attempt, ?wait, "retrying GitHub request");
            sleep(wait).await;
            attempt += 1;
        }
    }

    fn github_post(&self, path: &str, scheme: &str, token: &SecretString) -> RequestBuilder {
        self.http
            .post(format!("{}{path}", self.api))
            .timeout(REQUEST_TIMEOUT)
            .header(AUTHORIZATION, format!("{scheme} {}", token.expose_secret()))
    }

    async fn login(&self) -> Result<SecretString> {
        let (client_id, installation_id, key) = match &self.credentials {
            Credentials::App { client_id, installation_id, key } => {
                (client_id, installation_id, key)
            }
            Credentials::Token { file } => return read_token(file),
        };
        let path = format!("/app/installations/{installation_id}/access_tokens");
        let request = self.github_post(&path, "Bearer", &app_jwt(client_id, key)?);
        let installation: Token = self
            .send(request, false)
            .await?
            .expect(StatusCode::CREATED)
            .context("log in as the GitHub App")?
            .json()?;
        Ok(installation.token)
    }

    async fn admin(&self) -> Result<Admin> {
        let mut slot = self.admin.lock().await;
        if let Some(admin) = slot.as_ref()
            && admin.expires > unix_now() + 60
        {
            return Ok(admin.clone());
        }

        let login = self.login().await?;
        let scope = match &self.target.repo {
            Some(repo) => format!("repos/{}/{repo}", self.target.owner),
            None => format!("orgs/{}", self.target.owner),
        };
        let path = format!("/{scope}/actions/runners/registration-token");
        let request = self.github_post(&path, "Bearer", &login);
        let registration: Token = self
            .send(request, false)
            .await?
            .expect(StatusCode::CREATED)
            .context("get a runner registration token")?
            .json()?;

        #[derive(Deserialize)]
        struct Connection {
            url: String,
            token: SecretString,
        }
        let body = json!({"url": self.target.url.as_str().trim_end_matches('/'), "runner_event": "register"});
        let request = self
            .github_post("/actions/runner-registration", "RemoteAuth", &registration.token)
            .header(CONTENT_TYPE, "application/json")
            .body(body.to_string());
        // A new registration token is not always valid immediately.
        let connection: Connection = self
            .send(request, true)
            .await?
            .expect_success()
            .context("connect to the Actions service")?
            .json()?;
        let admin = Admin {
            url: connection.url.trim_end_matches('/').to_owned(),
            expires: jwt_expiry(&connection.token)?,
            token: connection.token,
        };
        *slot = Some(admin.clone());
        Ok(admin)
    }

    async fn request(
        &self,
        method: Method,
        path: &str,
        query: &[(&str, &str)],
        body: Option<serde_json::Value>,
        token: Option<&SecretString>,
    ) -> Result<Reply> {
        let admin = self.admin().await?;
        let token = token.unwrap_or(&admin.token);
        let mut request = self
            .http
            .request(method, format!("{}/{path}", admin.url))
            .timeout(REQUEST_TIMEOUT)
            .query(&[("api-version", API_VERSION)])
            .query(query)
            .header(CONTENT_TYPE, "application/json")
            .header(AUTHORIZATION, format!("Bearer {}", token.expose_secret()));
        if let Some(body) = body {
            request = request.body(body.to_string());
        }
        self.send(request, false).await
    }

    async fn find(&self) -> Result<(i64, Option<i64>)> {
        let group = match self.runner_group.as_deref() {
            Some(name) if !name.eq_ignore_ascii_case(DEFAULT_GROUP) => {
                let query = [("groupName", name)];
                let reply = self.request(Method::GET, GROUPS, &query, None, None).await?;
                let groups: List<Id> = reply.expect(StatusCode::OK)?.json()?;
                match groups.value.unwrap_or_default()[..] {
                    [Id { id }] => id,
                    _ => bail!("runner group {name:?} does not exist"),
                }
            }
            _ => DEFAULT_GROUP_ID,
        };
        let id = group.to_string();
        let query = [("runnerGroupId", id.as_str()), ("name", &self.scale_set_name)];
        let reply = self.request(Method::GET, SCALE_SETS, &query, None, None).await?;
        let sets: List<Id> = reply.expect(StatusCode::OK)?.json()?;
        match sets.value.unwrap_or_default()[..] {
            [] => Ok((group, None)),
            [Id { id }] => Ok((group, Some(id))),
            _ => bail!("several scale sets are named {:?}", self.scale_set_name),
        }
    }

    pub async fn check(&self) -> Result<()> {
        self.find().await.map(drop)
    }

    pub async fn register(&self) -> Result<i64> {
        let (group, existing) = self.find().await.context("find the scale set")?;
        let body = json!({
            "name": self.scale_set_name,
            "runnerGroupId": group,
            "labels": [{"type": "System", "name": self.scale_set_name}],
            "RunnerSetting": {"disableUpdate": true},
            "createdOn": "0001-01-01T00:00:00Z",
        });
        let (method, path) = match existing {
            Some(id) => (Method::PATCH, format!("{SCALE_SETS}/{id}")),
            None => (Method::POST, SCALE_SETS.to_owned()),
        };
        let reply = self.request(method, &path, &[], Some(body), None).await?;
        let set: Id = reply.expect(StatusCode::OK).context("register the scale set")?.json()?;
        *self.scale_set.lock().await = Some(set.id);
        Ok(set.id)
    }

    pub async fn unregister(&self) -> Result<()> {
        let (_, existing) = self.find().await?;
        let Some(id) = existing else {
            bail!("scale set {:?} does not exist", self.scale_set_name)
        };
        let path = format!("{SCALE_SETS}/{id}");
        let reply = self.request(Method::DELETE, &path, &[], None, None).await?;
        reply.expect(StatusCode::NO_CONTENT).map(drop)
    }

    async fn scale_set_path(&self) -> Result<String> {
        let id = self.scale_set.lock().await.context("the scale set is not registered")?;
        Ok(format!("{SCALE_SETS}/{id}"))
    }

    pub async fn open_session(&self, owner: &str) -> Result<Session<'_>> {
        let base = self.scale_set_path().await?;
        let body = json!({"sessionId": "00000000-0000-0000-0000-000000000000", "ownerName": owner});
        let path = format!("{base}/sessions");
        let reply = self.request(Method::POST, &path, &[], Some(body), None).await?;
        let state = reply.expect(StatusCode::OK).context("open a message session")?.json()?;
        Ok(Session { client: self, base, state: Mutex::new(state) })
    }
}

impl RunnerApi for Client {
    async fn create_runner(&self, name: &str) -> Result<JitRunner> {
        #[derive(Deserialize)]
        struct Jit {
            runner: Id,
            #[serde(rename = "encodedJITConfig")]
            config: SecretString,
        }
        let path = format!("{}/generatejitconfig", self.scale_set_path().await?);
        let body = json!({"name": name, "workFolder": ""});
        let reply = self.request(Method::POST, &path, &[], Some(body), None).await?;
        let jit: Jit = reply.expect(StatusCode::OK).context("create a runner")?.json()?;
        ensure!(
            !jit.config.expose_secret().is_empty() && !jit.config.expose_secret().contains('\n'),
            "GitHub sent an invalid runner configuration"
        );
        Ok(JitRunner { id: jit.runner.id, config: jit.config })
    }

    async fn remove_runner(&self, id: i64) -> Result<Removal> {
        let path = format!("{RUNNERS}/{id}");
        let reply = self.request(Method::DELETE, &path, &[], None, None).await?;
        if matches!(reply.status, StatusCode::NO_CONTENT | StatusCode::NOT_FOUND) {
            return Ok(Removal::Removed);
        }
        let err = reply.error();
        if err.exception.contains("AgentNotFoundException") {
            Ok(Removal::Removed)
        } else if err.exception.contains("JobStillRunningException") {
            Ok(Removal::Busy)
        } else {
            Err(err.into())
        }
    }
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct SessionState {
    session_id: String,
    message_queue_url: Url,
    message_queue_access_token: SecretString,
    #[serde(default)]
    statistics: Option<Statistics>,
}

pub struct Session<'a> {
    client: &'a Client,
    base: String,
    state: Mutex<SessionState>,
}

impl Session<'_> {
    pub async fn statistics(&self) -> Option<Statistics> {
        self.state.lock().await.statistics.clone()
    }

    async fn with_refresh<T>(&self, call: impl AsyncFn(SessionState) -> Result<T>) -> Result<T> {
        let state = self.state.lock().await.clone();
        match call(state).await {
            Err(err) if is_status(&err, StatusCode::UNAUTHORIZED) => {}
            result => return result,
        }
        let refreshed = {
            let mut state = self.state.lock().await;
            let path = format!("{}/sessions/{}", self.base, state.session_id);
            let reply = self.client.request(Method::PATCH, &path, &[], None, None).await?;
            *state = reply.expect(StatusCode::OK).context("refresh the session")?.json()?;
            state.clone()
        };
        call(refreshed).await
    }

    fn queue(&self, method: Method, url: Url, state: &SessionState) -> RequestBuilder {
        let token = state.message_queue_access_token.expose_secret();
        self.client
            .http
            .request(method, url)
            .timeout(REQUEST_TIMEOUT)
            .header(AUTHORIZATION, format!("Bearer {token}"))
    }

    pub async fn next(&self, last_id: i64, capacity: usize) -> Result<Option<Message>> {
        self.with_refresh(async |state| {
            let mut url = state.message_queue_url.clone();
            if last_id > 0 {
                url.query_pairs_mut().append_pair("lastMessageId", &last_id.to_string());
            }
            let request = self
                .queue(Method::GET, url, &state)
                .timeout(POLL_TIMEOUT)
                .header("Accept", format!("application/json; api-version={API_VERSION}"))
                .header("X-ScaleSetMaxCapacity", capacity);
            let reply = self.client.send(request, false).await?;
            if reply.status == StatusCode::ACCEPTED {
                return Ok(None);
            }
            Message::parse(&reply.expect(StatusCode::OK)?.body).map(Some)
        })
        .await
        .context("get the next message")
    }

    pub async fn acknowledge(&self, id: i64) -> Result<()> {
        self.with_refresh(async |state| {
            let mut url = state.message_queue_url.clone();
            url.set_path(&format!("{}/{id}", url.path()));
            let reply = self.client.send(self.queue(Method::DELETE, url, &state), false).await?;
            reply.expect(StatusCode::NO_CONTENT).map(drop)
        })
        .await
        .context("acknowledge a message")
    }

    pub async fn close(self) -> Result<()> {
        let id = self.state.into_inner().session_id;
        let path = format!("{}/sessions/{id}", self.base);
        let reply = self.client.request(Method::DELETE, &path, &[], None, None).await?;
        reply.expect(StatusCode::NO_CONTENT).map(drop)
    }
}

impl JobQueue for Session<'_> {
    async fn acquire(&self, request_ids: &[i64]) -> Result<()> {
        self.with_refresh(async |state| {
            let path = format!("{}/acquirejobs", self.base);
            let token = Some(&state.message_queue_access_token);
            let body = Some(json!(request_ids));
            let reply = self.client.request(Method::POST, &path, &[], body, token).await?;
            reply.expect(StatusCode::OK).map(drop)
        })
        .await
        .context("acquire jobs")
    }
}

async fn receive(request: RequestBuilder) -> reqwest::Result<(Reply, Option<Duration>)> {
    let mut response = request.send().await?;
    let hint = response
        .headers()
        .get(RETRY_AFTER)
        .and_then(|v| v.to_str().ok()?.parse().ok())
        .map(Duration::from_secs);
    let status = response.status();
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await? {
        body.extend_from_slice(&chunk);
        if body.len() > MAX_BODY {
            body.clear();
            break;
        }
    }
    Ok((Reply { status, body }, hint))
}

fn should_retry(status: StatusCode, retry_auth: bool) -> bool {
    status == StatusCode::TOO_MANY_REQUESTS
        || (status.is_server_error() && status != StatusCode::NOT_IMPLEMENTED)
        || (retry_auth && matches!(status, StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN))
}

fn api_base(url: &Url) -> Result<String> {
    let host = url.host_str().context("github.url has no host")?;
    let port = url.port().map(|p| format!(":{p}")).unwrap_or_default();
    Ok(match host {
        "github.com" | "www.github.com" => "https://api.github.com".to_owned(),
        h if h.ends_with(".ghe.com") => format!("https://api.{h}{port}"),
        h => format!("https://{h}{port}/api/v3"),
    })
}

fn unix_now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

fn jwt_expiry(token: &SecretString) -> Result<u64> {
    #[derive(Deserialize)]
    struct Claims {
        exp: u64,
    }
    // The token comes from GitHub over TLS. Only its lifetime matters here.
    jsonwebtoken::dangerous::insecure_decode::<Claims>(token.expose_secret())
        .map(|t| t.claims.exp)
        .ok()
        .context("GitHub sent an admin token without an expiry")
}

#[cfg(test)]
mod tests;
