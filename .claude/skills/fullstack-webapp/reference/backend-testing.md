# Backend: testing

- **Unit tests**: `#[cfg(test)] mod tests` next to the code, for pure logic only and with no DB.
- **Integration tests**: `tests/api.rs` against a real Postgres 16 container (testcontainers) and
  the real `build_router`, driven with `tower::ServiceExt::oneshot`. Don't mock Diesel; a real DB
  is what exercises the CHECK constraints, enums, collations and SQL.
- **External HTTP** goes through `wiremock`, injected via the `Config` endpoint fields.
- `cargo test` needs a Docker/Podman socket. The dev server doesn't.

## tests/common/mod.rs

Use `common/mod.rs`, not `common.rs`, so cargo doesn't build it as its own test binary.

```rust
use std::sync::Arc;

use axum::body::{to_bytes, Body};
use axum::http::{Request, Response, StatusCode};
use axum::Router;
use <app>_backend::auth::paseto::PasetoKey;
use <app>_backend::config::{AppConfig, Config, DatabaseConfig, LogFormat, SomeApiConfig};
use <app>_backend::{build_router, db, AppState};
use testcontainers::core::IntoContainerPort;
use testcontainers::runners::AsyncRunner;
use testcontainers::{ContainerAsync, ImageExt};
use testcontainers_modules::postgres::Postgres;
use tower::ServiceExt;

pub const TEST_PASETO_KEY_B64: &str = "BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc=";

/// A booted app backed by a real, ephemeral Postgres container. Keeping `_container` alive for
/// the struct's lifetime keeps the container running — dropping it tears it down.
pub struct TestApp {
    router: Router,
    database_url: String,
    _container: ContainerAsync<Postgres>,
}

/// Binds port 0 to let the OS pick an unused port, then releases it. Small TOCTOU race, but the
/// standard pattern and fine for tests.
fn free_local_port() -> u16 {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind an ephemeral port");
    listener.local_addr().expect("local addr").port()
}

async fn boot_container_and_migrate() -> (ContainerAsync<Postgres>, String) {
    // Pin the host port explicitly rather than asking testcontainers for the auto-assigned one:
    // rootless podman reports a published port's `HostIp` as `""` instead of `"0.0.0.0"`, and
    // testcontainers' port parser silently drops such bindings, so `get_host_port_ipv4()` fails
    // with `PortNotExposed`. Picking the port ourselves sidesteps the lookup. Real Docker is fine
    // either way.
    let host_port = free_local_port();
    let container = Postgres::default()
        .with_tag("16")
        .with_mapped_port(host_port, 5432.tcp())
        .start()
        .await
        .expect("failed to start postgres container");

    let database_url = format!("postgres://postgres:postgres@127.0.0.1:{host_port}/postgres");
    db::run_pending_migrations(&database_url).expect("failed to run migrations");
    (container, database_url)
}

fn base_config(database_url: String) -> Config {
    Config {
        app: AppConfig {
            paseto_key: TEST_PASETO_KEY_B64.to_string(),
            cookie_domain: "localhost".to_string(),
            listen_addr: "127.0.0.1:0".to_string(),
            log_format: LogFormat::Text,
        },
        database: DatabaseConfig { url: database_url, auto_migrate: false },
        // Every external endpoint defaults to an unroutable URL — tests must opt in to a mock.
        some_api: SomeApiConfig { endpoint: "http://127.0.0.1:0/unused".to_string() },
        storage: None,
    }
}

async fn app_state_for(config: Config) -> AppState {
    let pool = db::build_pool(&config.database.url);
    let paseto_key = Arc::new(
        PasetoKey::from_base64(&config.app.paseto_key).expect("valid base64 test paseto key"),
    );
    AppState { pool, http_client: reqwest::Client::new(), config, paseto_key }
}

impl TestApp {
    pub async fn spawn() -> Self {
        Self::spawn_with_config(|_| {}).await
    }

    /// Lets the caller override config (e.g. point an endpoint at a wiremock server) before the
    /// router is built.
    pub async fn spawn_with_config(customize: impl FnOnce(&mut Config)) -> Self {
        // A fresh process-wide spec cache per test — otherwise one test's registered routes leak
        // into another's `GET /api/openapi.json` assertions.
        axum_openapi3::reset_openapi();

        let (container, database_url) = boot_container_and_migrate().await;
        let mut config = base_config(database_url.clone());
        customize(&mut config);

        let router = build_router(app_state_for(config).await);
        TestApp { router, database_url, _container: container }
    }

    pub fn database_url(&self) -> String {
        self.database_url.clone()
    }

    pub async fn request(&self, req: Request<Body>) -> Response<Body> {
        self.router.clone().oneshot(req).await.expect("router is infallible")
    }
}

pub async fn body_json(response: Response<Body>) -> serde_json::Value {
    let bytes = to_bytes(response.into_body(), usize::MAX).await.expect("reading response body");
    serde_json::from_slice(&bytes).expect("response body is valid JSON")
}

pub fn json_request(method: &str, uri: &str, cookie: Option<&str>, body: serde_json::Value) -> Request<Body> {
    let mut builder = Request::builder().method(method).uri(uri).header("content-type", "application/json");
    if let Some(cookie) = cookie {
        builder = builder.header("cookie", cookie);
    }
    builder.body(Body::from(serde_json::to_vec(&body).unwrap())).unwrap()
}

pub fn plain_request(method: &str, uri: &str, cookie: Option<&str>) -> Request<Body> {
    let mut builder = Request::builder().method(method).uri(uri);
    if let Some(cookie) = cookie {
        builder = builder.header("cookie", cookie);
    }
    builder.body(Body::empty()).unwrap()
}

/// Builds a `Cookie` request-header value from a response's `Set-Cookie` headers.
pub fn extract_cookie_header(response: &Response<Body>) -> String {
    response
        .headers()
        .get_all("set-cookie")
        .iter()
        .filter_map(|v| v.to_str().ok())
        .map(|v| v.split(';').next().unwrap_or(v))
        .collect::<Vec<_>>()
        .join("; ")
}

pub fn assert_status(response: &Response<Body>, expected: StatusCode) {
    assert_eq!(response.status(), expected, "unexpected status (expected {expected})");
}
```

## tests/api.rs: helpers and test shapes

```rust
mod common;

use axum::http::StatusCode;
use common::{assert_status, body_json, extract_cookie_header, json_request, plain_request, TestApp};
use diesel::prelude::*;
use serde_json::json;
use wiremock::matchers::{method, path};
use wiremock::{Mock, MockServer, ResponseTemplate};

/// No API route promotes admins (by design), so tests reach around the API with a direct
/// sync connection — the same way an operator would.
fn promote_to_admin(database_url: &str, user_id: uuid::Uuid) {
    use <app>_backend::db::schema::users::dsl::*;
    let mut conn = diesel::pg::PgConnection::establish(database_url).unwrap();
    diesel::update(users.filter(id.eq(user_id))).set(is_admin.eq(true)).execute(&mut conn).unwrap();
}

async fn register_and_login(app: &TestApp, username: &str) -> (uuid::Uuid, String) {
    let res = app.request(json_request("POST", "/api/auth/register", None, json!({
        "username": username,
        "email": format!("{username}@example.com"),
        "password": "correcthorsebattery",
    }))).await;
    assert_status(&res, StatusCode::OK);
    let user_id = body_json(res).await["id"].as_str().unwrap().parse().unwrap();

    let res = app.request(json_request("POST", "/api/auth/login", None,
        json!({"username": username, "password": "correcthorsebattery"}))).await;
    assert_status(&res, StatusCode::OK);
    (user_id, extract_cookie_header(&res))
}

// For an admin: register_and_login → promote_to_admin → log in again, so the new access token
// carries the `adm` claim.

#[tokio::test]
async fn healthz_reports_ok_when_database_is_reachable() {
    let app = TestApp::spawn().await;
    let res = app.request(plain_request("GET", "/api/healthz", None)).await;
    assert_status(&res, StatusCode::OK);
}

#[tokio::test]
async fn openapi_document_is_well_formed() {
    let app = TestApp::spawn().await;
    let res = app.request(plain_request("GET", "/api/openapi.json", None)).await;
    assert_status(&res, StatusCode::OK);
    let spec = body_json(res).await;
    assert!(spec["paths"]["/api/auth/me"].is_object());
}

#[tokio::test]
async fn external_metadata_comes_from_mocked_provider() {
    let mock = MockServer::start().await;
    Mock::given(method("GET"))
        .and(path("/oembed"))
        .respond_with(ResponseTemplate::new(200).set_body_json(json!({"title": "x"})))
        .mount(&mock)
        .await;

    let app = TestApp::spawn_with_config(|c| {
        c.some_api.endpoint = format!("{}/oembed", mock.uri());
    }).await;
    // ... create the resource, assert the stored metadata
}
```

Cover these for each resource: the happy path, anonymous → 401, another user → 403, admin
override, unknown id → 404, visibility filtering in lists, specific 409 messages, and the
feature flag both on and off.

Unit-level wiremock cases for an external client (non-2xx, malformed JSON, unreachable) must
assert the degradation you designed, e.g. metadata stays `None`.

## File storage (S3)

When an app stores files, use `object_store` with the `aws` feature (S3, or any S3-compatible
service via `endpoint`). Make it an optional `Option<...>` config section, so a missing section
turns the feature off and its routes return 404. Hand out downloads as short-lived presigned URLs
(`Signer::signed_url`) instead of streaming files through the API. In `object_store` 0.14 the
`put`/`delete` helpers live on the `ObjectStoreExt` trait.

Tests run against **Adobe S3Mock**. MinIO no longer publishes container images, so it can't be
pulled. S3Mock doesn't verify signatures, so a test proves a presigned URL points at the right
object but not that its signature is valid. Note that gap where it matters.

```rust
/// An S3-compatible test server with an empty `files` bucket, plus the matching config. Keep the
/// container alive for as long as the app uses it.
pub async fn start_s3() -> (ContainerAsync<testcontainers::GenericImage>, StorageConfig) {
    use testcontainers::core::WaitFor;
    let host_port = free_local_port();
    let container = testcontainers::GenericImage::new("docker.io/adobe/s3mock", "4.7.0")
        .with_wait_for(WaitFor::message_on_stdout("Started S3MockApplication"))
        .with_env_var("COM_ADOBE_TESTING_S3MOCK_STORE_INITIAL_BUCKETS", "files")
        .with_mapped_port(host_port, 9090.tcp())
        .start()
        .await
        .expect("failed to start s3mock container");
    let config = StorageConfig {
        bucket: "files".into(),
        region: "us-east-1".into(),
        endpoint: Some(format!("http://127.0.0.1:{host_port}")),
        access_key_id: "test".into(),
        secret_access_key: "test".into(),
        allow_http: true,
    };
    (container, config)
}
```

Browser tests start the same image in `e2e/run.sh`, and CI runs it as a service
(`adobe/s3mock:4.7.0`, port 9090, `COM_ADOBE_TESTING_S3MOCK_STORE_INITIAL_BUCKETS`).

## Running

```sh
cd backend
cargo test
cargo test --features some_feature
```

**Rootless Podman**: if tests fail with a socket error or `PortNotExposed`:
`export DOCKER_HOST=unix:///run/user/$(id -u)/podman/podman.sock`

CI needs a Docker-enabled runner for the integration suite.

## Coverage

```sh
rustup component add llvm-tools-preview && cargo install cargo-llvm-cov   # once
cargo llvm-cov --summary-only
cargo llvm-cov --features some_feature --html     # → target/llvm-cov/html/index.html
cargo llvm-cov report --summary-only              # re-print last run
```
