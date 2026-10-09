# Backend core: Cargo.toml, config, startup, main, lib

Replace `<app>` with the crate/app name (crate `<app>-backend`, lib path `<app>_backend`).

## Cargo.toml

```toml
[package]
name = "<app>-backend"
version = "0.1.0"
edition = "2024"

[features]
default = []
# Risky/unfinished features go here, off by default. Document each in the README.
# some_feature = []

[dependencies]
argon2 = "0.6"
axum = "0.8"
axum-openapi3 = "0.2"
base64 = "0.23"
chrono = { version = "0.4", features = ["serde"] }
clap = { version = "4", features = ["derive"] }
cookie = "0.18"
diesel = { version = "2.3", features = ["postgres", "uuid", "chrono", "serde_json"] }
diesel-async = { version = "0.9", features = ["postgres", "deadpool"] }
diesel-derive-enum = { version = "2.1", features = ["postgres"] }
diesel_migrations = "2.3"
reqwest = { version = "0.13", features = ["json", "query"] }
rusty_paseto = "0.10"
serde = { version = "1", features = ["derive"] }
serde_json = "1"
thiserror = "2"
time = "0.3"
tokio = { version = "1", features = ["full"] }
toml = "1"
tower = "0.5"
tower-cookies = "0.11"
tracing = "0.1"
tracing-subscriber = { version = "0.3", features = ["env-filter", "json"] }
url = "2"
utoipa = { version = "5", features = ["uuid", "chrono"] }
uuid = { version = "1", features = ["v4", "serde"] }

[dev-dependencies]
testcontainers = "0.27"
testcontainers-modules = { version = "0.15", features = ["postgres"] }
tower = { version = "0.5", features = ["util"] }
wiremock = "0.6"
```

## config/local.example.toml (committed; copy to local.toml, which is gitignored)

```toml
# Copy this file to local.toml (gitignored) and fill in real values.
# local.toml is never committed and is loaded via `cargo run -- --config config/local.toml`.

database_url = "postgres://<app>:password@localhost/<app>"

# Generate with: openssl rand -base64 32
paseto_key = "REPLACE_WITH_OUTPUT_OF_openssl_rand_-base64_32"

cookie_domain = "localhost"
listen_addr = "127.0.0.1:3000"

# "text" (default) for a terminal; "json" when deployed somewhere whose log pipeline parses
# JSON lines (one object per line, top-level `level` and `message`).
# log_format = "text"
```

## src/config.rs

```rust
use std::path::Path;

use serde::Deserialize;

use crate::startup::StartupError;

#[derive(Debug, Clone, Deserialize)]
pub struct Config {
    pub database_url: String,
    pub paseto_key: String,
    pub cookie_domain: String,
    pub listen_addr: String,
    /// Overridable so integration tests can point this at a local mock server instead of the
    /// real internet — defaults to the real provider endpoint in production.
    /// (One such field per external HTTP endpoint the app calls.)
    #[serde(default = "default_some_api_endpoint")]
    pub some_api_endpoint: String,
    /// Dev-only convenience: run pending migrations automatically at startup. Off by default —
    /// never enable in prod (run the `migrate` subcommand before starting the server instead).
    #[serde(default)]
    pub auto_migrate: bool,
    /// `text` for humans in a terminal; `json` when the deploy environment's log pipeline wants
    /// one JSON object per line (with top-level `level` and `message`).
    #[serde(default)]
    pub log_format: LogFormat,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LogFormat {
    #[default]
    Text,
    Json,
}

fn default_some_api_endpoint() -> String {
    crate::some_client::DEFAULT_ENDPOINT.to_string()
}

impl Config {
    pub fn load(path: &Path) -> Result<Self, StartupError> {
        let raw = std::fs::read_to_string(path).map_err(|source| StartupError::ConfigRead {
            path: path.to_path_buf(),
            source,
        })?;
        let config: Config = toml::from_str(&raw).map_err(|source| StartupError::ConfigParse {
            path: path.to_path_buf(),
            source,
        })?;
        Ok(config)
    }
}
```

## src/startup.rs

```rust
use std::path::PathBuf;

/// Errors that can occur while bringing the process up: reading config, connecting to the
/// database, decoding the PASETO key, binding the listener. Distinct from `AppError` — nothing
/// here ever becomes an HTTP response; it's read by a human from stderr and the process exits.
#[derive(Debug, thiserror::Error)]
pub enum StartupError {
    #[error("failed to read config file {path}: {source}")]
    ConfigRead {
        path: PathBuf,
        #[source]
        source: std::io::Error,
    },
    #[error("failed to parse config file {path}: {source}")]
    ConfigParse {
        path: PathBuf,
        #[source]
        source: toml::de::Error,
    },
    #[error("failed to connect to database: {0}")]
    DbConnection(#[from] diesel::ConnectionError),
    #[error("failed to run pending migrations: {0}")]
    Migration(#[from] Box<dyn std::error::Error + Send + Sync>),
    #[error("paseto_key is not valid base64: {0}")]
    PasetoKeyBase64(#[from] base64::DecodeError),
    #[error("paseto_key must decode to exactly 32 bytes, got {0}")]
    PasetoKeyLength(usize),
    #[error(transparent)]
    Io(#[from] std::io::Error),
}
```

## src/main.rs

`<app>-backend --config <path>` runs the server; `<app>-backend --config <path> migrate`
applies pending migrations and exits. Run `migrate` as a separate step before starting a new
version (a deploy step, an init container, ...) so a failed migration stops the rollout instead
of crash-looping the server.

```rust
use std::path::PathBuf;
use std::sync::Arc;

use <app>_backend::config::LogFormat;
use <app>_backend::startup::StartupError;
use <app>_backend::{AppState, auth::paseto::PasetoKey, build_router, config::Config, db};
use clap::{Parser, Subcommand};

#[derive(Parser, Debug)]
#[command(name = "<app>-backend")]
struct Cli {
    #[arg(long)]
    config: PathBuf,
    #[command(subcommand)]
    command: Option<Command>,
}

#[derive(Subcommand, Debug)]
enum Command {
    /// Run the HTTP server (the default when no subcommand is given).
    Serve,
    /// Apply pending database migrations, then exit.
    Migrate,
}

#[tokio::main]
async fn main() {
    // `Result<(), StartupError>` as main's own return type would print via `Debug` on exit,
    // which for a derived thiserror enum is a noisy struct dump rather than the readable
    // `#[error(...)]` message — so print `Display` ourselves before exiting.
    if let Err(err) = run().await {
        eprintln!("Error: {err}");
        std::process::exit(1);
    }
}

async fn run() -> Result<(), StartupError> {
    let cli = Cli::parse();
    // Loaded before tracing is initialized, since the log format comes from the config — a
    // config error still reaches the user via `main`'s eprintln.
    let config = Config::load(&cli.config)?;
    init_tracing(config.log_format);

    match cli.command.unwrap_or(Command::Serve) {
        Command::Migrate => {
            tracing::info!("running pending migrations");
            db::run_pending_migrations(&config.database_url)?;
            tracing::info!("migrations complete");
            Ok(())
        }
        Command::Serve => serve(config).await,
    }
}

fn init_tracing(format: LogFormat) {
    let builder =
        tracing_subscriber::fmt().with_env_filter(tracing_subscriber::EnvFilter::from_default_env());
    match format {
        LogFormat::Text => builder.init(),
        LogFormat::Json => builder.json().flatten_event(true).init(),
    }
}

async fn serve(config: Config) -> Result<(), StartupError> {
    let listen_addr = config.listen_addr.clone();

    if config.auto_migrate {
        tracing::info!("auto_migrate enabled, running pending migrations");
        db::run_pending_migrations(&config.database_url)?;
    }

    let pool = db::build_pool(&config.database_url);
    let http_client = reqwest::Client::new();
    let paseto_key = Arc::new(PasetoKey::from_base64(&config.paseto_key)?);
    let state = AppState { pool, http_client, config, paseto_key };
    let app = build_router(state);

    let listener = tokio::net::TcpListener::bind(&listen_addr).await?;
    tracing::info!(%listen_addr, "listening");
    axum::serve(listener, app).await?;

    Ok(())
}
```

## src/lib.rs

`build_router` lives in the lib so `main.rs` and `tests/` build the exact same router.

```rust
pub mod api_types;
pub mod auth;
pub mod authz;
pub mod config;
pub mod db;
pub mod error;
pub mod models;
pub mod routes;
pub mod startup;

use std::sync::Arc;

use axum::extract::FromRef;
use axum::http::StatusCode;
use axum::response::IntoResponse;
use axum::routing::get;
use axum::{Json, Router};
use tower_cookies::CookieManagerLayer;
use utoipa::openapi::{InfoBuilder, OpenApiBuilder};

use auth::paseto::PasetoKey;
use config::Config;
use db::{DbConn, DbPool};
use diesel_async::RunQueryDsl;
use error::AppError;

#[derive(Clone)]
pub struct AppState {
    pub pool: DbPool,
    pub http_client: reqwest::Client,
    pub config: Config,
    pub paseto_key: Arc<PasetoKey>,
}

// FromRef impls let generic extractors (DbConn, Session) pull just what they need from state.
impl FromRef<AppState> for DbPool {
    fn from_ref(state: &AppState) -> DbPool {
        state.pool.clone()
    }
}

impl FromRef<AppState> for Arc<PasetoKey> {
    fn from_ref(state: &AppState) -> Arc<PasetoKey> {
        state.paseto_key.clone()
    }
}

async fn openapi_spec() -> impl IntoResponse {
    let spec = axum_openapi3::build_openapi(|| {
        OpenApiBuilder::new().info(
            InfoBuilder::new()
                .title("<App> API")
                .version(env!("CARGO_PKG_VERSION")),
        )
    });
    Json(serde_json::to_value(&*spec).expect("openapi spec serializes"))
}

/// Liveness/readiness probe target. Round-trips the database so an instance that can't reach
/// Postgres stops receiving traffic; pool exhaustion or an unreachable database surfaces as a 503
/// via `DbConn`'s rejection. Plain route, not `#[endpoint]`: it's operational, not part of the API.
async fn healthz(mut conn: DbConn) -> Result<StatusCode, AppError> {
    diesel::sql_query("SELECT 1").execute(&mut *conn).await?;
    Ok(StatusCode::OK)
}

pub fn build_router(state: AppState) -> Router {
    // Each sub-router's handlers already declare their full absolute `/api/...` path in their
    // `#[endpoint(path = ...)]` attribute (required so the generated OpenAPI spec doesn't
    // collide two resources' same-shaped relative paths, e.g. both `/{id}`, into one merged
    // entry) — so these are composed with `.merge()`, not `.nest(prefix, ...)`, which would
    // otherwise double the prefix.
    let router = Router::new()
        .route("/api/openapi.json", get(openapi_spec))
        .route("/api/healthz", get(healthz))
        .merge(routes::auth::router())
        .merge(routes::items::router())
        .merge(routes::admin::router(state.clone()));

    #[cfg(feature = "some_feature")]
    let router = router.merge(routes::some_feature::router());

    router.layer(CookieManagerLayer::new()).with_state(state)
}
```
