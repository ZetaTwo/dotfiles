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
figment = { version = "0.10", features = ["toml"] }
reqwest = { version = "0.13", features = ["json", "query"] }
rusty_paseto = "0.10"
serde = { version = "1", features = ["derive"] }
serde_json = "1"
thiserror = "2"
time = "0.3"
tokio = { version = "1", features = ["full"] }
tower = "0.5"
tower-cookies = "0.11"
tracing = "0.1"
tracing-subscriber = { version = "0.3", features = ["env-filter", "json"] }
url = "2"
utoipa = { version = "5", features = ["uuid", "chrono"] }
uuid = { version = "1", features = ["v4", "v5", "serde"] }

[dev-dependencies]
testcontainers = "0.27"
testcontainers-modules = { version = "0.15", features = ["postgres"] }
tower = { version = "0.5", features = ["util"] }
wiremock = "0.6"
```

## config/local.example.toml (committed; copy to local.toml, which is gitignored)

One section per concern. `migrate` reads only `[database]`, so the deploy's migration step
needs no app secrets.

```toml
# Copy this file to local.toml (gitignored) and fill in real values.
# local.toml is never committed and is loaded via `cargo run -- --config config/local.toml`.

[app]
# Generate with: openssl rand -base64 32
paseto_key = "REPLACE_WITH_OUTPUT_OF_openssl_rand_-base64_32"

cookie_domain = "localhost"
listen_addr = "127.0.0.1:3000"

# "text" (default) for a terminal; "json" when deployed somewhere whose log pipeline parses
# JSON lines (one object per line, top-level `level` and `message`).
# log_format = "text"

[database]
url = "postgres://<app>:password@localhost/<app>"
# Debug builds only: run pending migrations at server start.
# auto_migrate = false

# Lets `seed` insert test data. Staging only; never set it in production.
# [seed]
# enabled = true

# Optional; defaults to the real endpoints. One section per external service.
# [some_api]
# endpoint = "https://api.example.com"
```

## src/config.rs

Loaded with figment rather than plain `toml::from_str`, because `extract_inner("database")`
lets `migrate` read one section and ignore the rest.

```rust
use std::path::Path;

use figment::Figment;
use figment::providers::{Format, Toml};
use serde::Deserialize;

use crate::startup::StartupError;

#[derive(Debug, Clone, Deserialize)]
pub struct DatabaseConfig {
    pub url: String,
    /// Run pending migrations when the server starts. Debug builds only: deployments run the
    /// `migrate` subcommand before starting a new version.
    #[cfg(debug_assertions)]
    #[serde(default)]
    pub auto_migrate: bool,
}

#[derive(Debug, Clone, Deserialize)]
pub struct AppConfig {
    pub paseto_key: String,
    pub cookie_domain: String,
    pub listen_addr: String,
    /// `text` for terminals; `json` when deployed, for the log pipeline.
    #[serde(default)]
    pub log_format: LogFormat,
}

#[derive(Debug, Clone, Deserialize)]
pub struct Config {
    pub app: AppConfig,
    pub database: DatabaseConfig,
    /// Every external HTTP endpoint the app calls is a config field defaulting to the real URL —
    /// the seam tests use to point it at wiremock. Group them per service.
    #[serde(default)]
    pub some_api: SomeApiConfig,
    /// An optional integration is an `Option` section: absent = feature off.
    pub storage: Option<StorageConfig>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(default)]
pub struct SomeApiConfig {
    pub endpoint: String,
}

impl Default for SomeApiConfig {
    fn default() -> Self {
        Self { endpoint: crate::some_client::DEFAULT_ENDPOINT.to_string() }
    }
}

/// File storage (see backend-testing.md, File storage). Only for apps that store files.
#[derive(Debug, Clone, Deserialize)]
pub struct StorageConfig {
    pub bucket: String,
    pub region: String,
    /// Set for S3-compatible services; unset means AWS.
    pub endpoint: Option<String>,
    pub access_key_id: String,
    pub secret_access_key: String,
    /// Only for a local test server over plain http.
    #[serde(default)]
    pub allow_http: bool,
}

/// `seed`'s `--config` file: `[database]` plus the `[seed]` guard that only staging's config has.
#[derive(Debug, Clone, Deserialize)]
pub struct SeedFile {
    pub database: DatabaseConfig,
    #[serde(default)]
    pub seed: SeedConfig,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct SeedConfig {
    #[serde(default)]
    pub enabled: bool,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LogFormat {
    #[default]
    Text,
    Json,
}

/// `file_exact` reads exactly `path`, without `file`'s parent-directory search. A missing file
/// surfaces as a "missing field" error.
fn figment_for(path: &Path) -> Figment {
    Figment::new().merge(Toml::file_exact(path))
}

fn config_error(path: &Path) -> impl FnOnce(figment::Error) -> StartupError {
    move |source| StartupError::Config { path: path.to_path_buf(), source: Box::new(source) }
}

/// Loads the full app config — `serve`'s `--config` file.
pub fn load(path: &Path) -> Result<Config, StartupError> {
    figment_for(path).extract().map_err(config_error(path))
}

/// Loads just `[database]` — `migrate`'s `--config` file. Other sections are ignored.
pub fn load_database(path: &Path) -> Result<DatabaseConfig, StartupError> {
    figment_for(path).extract_inner("database").map_err(config_error(path))
}

/// Loads `[database]` and `[seed]` — `seed`'s `--config` file. Other sections are ignored.
pub fn load_seed(path: &Path) -> Result<SeedFile, StartupError> {
    figment_for(path).extract().map_err(config_error(path))
}
```

Unit-test the loaders against temp files: a full config with defaults filled in, a
`[database]`-only file that `load_database` accepts and `load` rejects, `[seed]` off unless set,
and a missing file's error naming the path.

## src/startup.rs

```rust
use std::path::PathBuf;

/// Errors that can occur while bringing the process up: reading config, connecting to the
/// database, decoding the PASETO key, binding the listener, seeding. Distinct from `AppError` —
/// nothing here ever becomes an HTTP response; main logs or prints it and the process exits.
#[derive(Debug, thiserror::Error)]
pub enum StartupError {
    #[error("failed to load config file {path}: {source}")]
    Config {
        path: PathBuf,
        #[source]
        source: Box<dyn std::error::Error + Send + Sync>,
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
    #[error("seeding is not enabled in {0}: it needs `[seed] enabled = true` (staging only)")]
    SeedDisabled(PathBuf),
    #[error("seeding failed: {0}")]
    Seed(#[from] crate::error::AppError),
}
```

## src/main.rs

- `<app>-backend --config <path>` (or `serve`) runs the server from the full config, and
  shuts down gracefully on SIGTERM.
- `migrate` applies pending migrations and exits, reading only `[database]`. Run it as its own
  step before starting a new version (a deploy step, an initContainer), so a failed migration
  stops the rollout instead of crash-looping the server.
- `seed` inserts staging test data and exits (see src/seed.rs below), refusing unless the config
  has `[seed] enabled = true`.

```rust
use std::path::PathBuf;
use std::sync::Arc;

use <app>_backend::config::{self, Config, LogFormat};
use <app>_backend::startup::StartupError;
use <app>_backend::{AppState, auth::paseto::PasetoKey, build_router, db};
use clap::{Parser, Subcommand};
use diesel::Connection;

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
    /// Apply pending database migrations, then exit. Reads only the config's `[database]` section.
    Migrate,
    /// Insert staging test data (idempotent), then exit. Refuses unless the config has
    /// `[seed] enabled = true`.
    Seed,
}

#[tokio::main]
async fn main() {
    // Print `Display` ourselves; returning the error from main would print its `Debug`. Once
    // tracing is up (always, for migrate and seed), it's an ERROR log line, which alerting sees.
    if let Err(err) = run().await {
        if tracing::dispatcher::has_been_set() {
            tracing::error!("{err}");
        } else {
            eprintln!("Error: {err}");
        }
        std::process::exit(1);
    }
}

async fn run() -> Result<(), StartupError> {
    let cli = Cli::parse();

    match cli.command.unwrap_or(Command::Serve) {
        Command::Migrate => {
            // Always a non-interactive deploy step, so always json.
            init_tracing(LogFormat::Json);
            tracing::info!("running pending migrations");
            let db = config::load_database(&cli.config)?;
            db::run_pending_migrations(&db.url)?;
            tracing::info!("migrations complete");
            Ok(())
        }
        Command::Seed => {
            init_tracing(LogFormat::Json);
            let file = config::load_seed(&cli.config)?;
            if !file.seed.enabled {
                return Err(StartupError::SeedDisabled(cli.config));
            }
            let mut conn = diesel::pg::PgConnection::establish(&file.database.url)?;
            let inserted = <app>_backend::seed::run(&mut conn)?;
            tracing::info!(inserted, "seeding complete");
            Ok(())
        }
        Command::Serve => {
            // Before tracing init, since the log format comes from the config.
            let config: Config = config::load(&cli.config)?;
            init_tracing(config.app.log_format);
            serve(config).await
        }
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
    let listen_addr = config.app.listen_addr.clone();

    #[cfg(debug_assertions)]
    if config.database.auto_migrate {
        tracing::info!("auto_migrate enabled, running pending migrations");
        db::run_pending_migrations(&config.database.url)?;
    }

    let pool = db::build_pool(&config.database.url);
    let http_client = reqwest::Client::new();
    let paseto_key = Arc::new(PasetoKey::from_base64(&config.app.paseto_key)?);
    let state = AppState { pool, http_client, config, paseto_key };
    let app = build_router(state);

    let listener = tokio::net::TcpListener::bind(&listen_addr).await?;
    tracing::info!(%listen_addr, "listening");
    axum::serve(listener, app).with_graceful_shutdown(shutdown_signal()).await?;
    tracing::info!("shut down");

    Ok(())
}

/// SIGTERM (Kubernetes, podman stop) or Ctrl-C. As a container's PID 1 the process gets no default
/// SIGTERM action, so without this it would be SIGKILLed after the grace period.
async fn shutdown_signal() {
    use tokio::signal::unix::{SignalKind, signal};
    let mut sigterm = signal(SignalKind::terminate()).expect("install SIGTERM handler");
    tokio::select! {
        _ = sigterm.recv() => {}
        _ = tokio::signal::ctrl_c() => {}
    }
    tracing::info!("shutdown signal received, finishing in-flight requests");
}
```

## src/seed.rs

Staging test data, run on every rollout (after `migrate`). Rules:
- **Idempotent.** Every row has a fixed id, a UUIDv5 of a stable name, and every insert is
  `on_conflict_do_nothing()`. Re-runs add nothing, and `run` returns how many rows were new.
- **Real rows win.** A conflict on a natural key (username, email, a date) skips the seed row.
  Afterwards, load which seed users actually exist and skip anything that depends on a missing one.
- **Nobody can log in as a seed user.** Give them an unusable credential, such as a random
  password nobody knows, no password, or no linked identity.
- **It rolls forward.** Key time-dependent rows by their date or week (`prompt/{date}`,
  `event/weekly/{iso_week}`), so each run adds the current window and staging never goes stale.
- **One transaction.** Use a sync `PgConnection`, like the migration step.

```rust
use diesel::pg::PgConnection;
use diesel::prelude::*;
use uuid::Uuid;

use crate::db::schema::{items, users};
use crate::error::AppError;

/// Namespace for the seeded rows' UUIDv5 ids.
const NAMESPACE: Uuid = Uuid::from_u128(0x6170_705f_7365_6564_0000_0000_0000_0001);

const USERS: &[&str] = &["marit", "oskar", "lune"];

fn id(name: &str) -> Uuid {
    Uuid::new_v5(&NAMESPACE, name.as_bytes())
}

/// Seeds the database, returning how many rows were new.
pub fn run(conn: &mut PgConnection) -> Result<usize, AppError> {
    conn.transaction(|conn| {
        let mut inserted = 0;
        for name in USERS {
            inserted += diesel::insert_into(users::table)
                .values((
                    users::id.eq(id(&format!("user/{name}"))),
                    users::username.eq(*name),
                    users::email.eq(format!("{name}@seed.<app>.invalid")),
                    // A random password nobody knows: seed users can't log in.
                    users::password_hash
                        .eq(crate::auth::password::hash_password(&Uuid::new_v4().to_string())?),
                ))
                .on_conflict_do_nothing()
                .execute(conn)?;
        }
        // Only seed users that exist: a real account may already hold one of these names.
        let authors: Vec<Uuid> = users::table
            .filter(users::id.eq_any(USERS.iter().map(|n| id(&format!("user/{n}")))))
            .select(users::id)
            .order(users::id)
            .load(conn)?;
        if authors.is_empty() {
            return Ok(inserted);
        }

        let today = chrono::Utc::now().date_naive();
        inserted += diesel::insert_into(items::table)
            .values((
                items::id.eq(id(&format!("item/{today}"))),
                items::user_id.eq(authors[0]),
                items::text_content.eq("Seeded for today"),
            ))
            .on_conflict_do_nothing()
            .execute(conn)?;
        Ok(inserted)
    })
}
```

Test it in `tests/seed.rs` against the testcontainers database:
- Running it twice inserts rows the first time and 0 the second.
- The API serves the seeded data as a usable whole.
- A real account that already holds a seed username keeps it, and the seed rows that depend on
  that user are skipped.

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
pub mod seed;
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
