# Backend: AppError, database pool/extractor, migrations

## src/error.rs

4xx returns its hand-written Display text. 5xx returns a fixed generic message and logs the full
source chain. Add domain-specific 5xx variants as `{ context: &'static str, #[source] source }`
so the log line says what was being attempted.

```rust
use std::error::Error as StdError;

use axum::{Json, http::StatusCode, response::{IntoResponse, Response}};
use rusty_paseto::Error as PasetoError;
use serde::Serialize;

#[derive(Debug, thiserror::Error)]
pub enum AppError {
    #[error("not found")]
    NotFound,
    #[error("unauthorized")]
    Unauthorized,
    #[error("forbidden")]
    Forbidden,
    #[error("validation error: {0}")]
    Validation(String),
    #[error("conflict: {0}")]
    Conflict(String),
    #[error("database error: {0}")]
    Database(#[from] diesel::result::Error),
    #[error("pool error: {0}")]
    Pool(#[from] diesel_async::pooled_connection::deadpool::PoolError),
    #[error("{context}: {source}")]
    Paseto {
        context: &'static str,
        #[source]
        source: PasetoError,
    },
    #[error("{context}: {source}")]
    PasswordHash {
        context: &'static str,
        #[source]
        source: Box<dyn StdError + Send + Sync + 'static>,
    },
}

#[derive(Serialize)]
struct ErrorBody {
    error: String,
    code: &'static str,
}

impl IntoResponse for AppError {
    fn into_response(self) -> Response {
        let (status, code) = match &self {
            AppError::NotFound => (StatusCode::NOT_FOUND, "not_found"),
            AppError::Unauthorized => (StatusCode::UNAUTHORIZED, "unauthorized"),
            AppError::Forbidden => (StatusCode::FORBIDDEN, "forbidden"),
            AppError::Validation(_) => (StatusCode::BAD_REQUEST, "validation_error"),
            AppError::Conflict(_) => (StatusCode::CONFLICT, "conflict"),
            AppError::Database(_) => (StatusCode::INTERNAL_SERVER_ERROR, "database_error"),
            AppError::Pool(_) => (StatusCode::SERVICE_UNAVAILABLE, "pool_exhausted"),
            AppError::Paseto { .. } => (StatusCode::INTERNAL_SERVER_ERROR, "paseto_error"),
            AppError::PasswordHash { .. } => {
                (StatusCode::INTERNAL_SERVER_ERROR, "password_hash_error")
            }
        };

        if status.is_server_error() {
            self.log_server_error(status, code);
        }

        // 4xx variants keep their hand-authored, already-safe Display text as the client-facing
        // message. 5xx variants get a fixed generic message — the real detail went to the log.
        let client_message = if status.is_server_error() {
            match status {
                StatusCode::SERVICE_UNAVAILABLE => "service temporarily unavailable".to_string(),
                _ => "internal server error".to_string(),
            }
        } else {
            self.to_string()
        };

        (status, Json(ErrorBody { error: client_message, code })).into_response()
    }
}

impl AppError {
    /// Logs this error's Display text plus its whole `source()` chain. Works uniformly across
    /// every 5xx variant because each wrapped field is a real `std::error::Error` — thiserror's
    /// derived `source()` does the chain setup for free.
    fn log_server_error(&self, status: StatusCode, code: &'static str) {
        let mut chain = Vec::new();
        let mut cur: Option<&(dyn StdError + 'static)> = StdError::source(self);
        while let Some(err) = cur {
            chain.push(err.to_string());
            cur = err.source();
        }

        tracing::error!(
            status = status.as_u16(),
            code,
            error = %self,
            source_chain = ?chain,
            "request failed",
        );
    }
}

#[cfg(test)]
mod tests {
    use axum::body::to_bytes;

    use super::*;

    async fn body_json(response: Response) -> serde_json::Value {
        let bytes = to_bytes(response.into_body(), usize::MAX).await.unwrap();
        serde_json::from_slice(&bytes).unwrap()
    }

    #[tokio::test]
    async fn database_errors_hide_internal_detail_from_the_client() {
        let response = AppError::Database(diesel::result::Error::NotFound).into_response();
        assert_eq!(response.status(), StatusCode::INTERNAL_SERVER_ERROR);
        let body = body_json(response).await;
        assert_eq!(body["error"], "internal server error");
        assert_eq!(body["code"], "database_error");
    }

    #[tokio::test]
    async fn pool_errors_get_a_generic_503_message() {
        let err = AppError::Pool(diesel_async::pooled_connection::deadpool::PoolError::Closed);
        let response = err.into_response();
        assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
        let body = body_json(response).await;
        assert_eq!(body["error"], "service temporarily unavailable");
        assert_eq!(body["code"], "pool_exhausted");
    }

    #[tokio::test]
    async fn validation_and_conflict_messages_are_unchanged() {
        let body = body_json(AppError::Validation("x".into()).into_response()).await;
        assert_eq!(body["error"], "validation error: x");
        assert_eq!(body["code"], "validation_error");
    }
}
```

### Mapping constraint violations to specific 409s

```rust
.get_result(&mut *conn)
.await
.map_err(|e| match e {
    diesel::result::Error::DatabaseError(
        diesel::result::DatabaseErrorKind::UniqueViolation,
        ref info,
    ) => AppError::Conflict(conflict_message(info.constraint_name())),
    other => AppError::Database(other),
})?;

/// Uses Postgres's autogenerated `<table>_<column>_key` names (plain column-level UNIQUE, no
/// explicit name). Falls back to a generic message for unknown names so an unrelated future
/// schema change degrades gracefully. Unit-test this function directly.
fn conflict_message(constraint_name: Option<&str>) -> String {
    match constraint_name {
        Some("users_username_key") => "username already taken".into(),
        Some("users_email_key") => "email already taken".into(),
        _ => "username or email already taken".into(),
    }
}
```

## src/db/mod.rs

```rust
pub mod schema;

use std::ops::{Deref, DerefMut};
use std::time::{Duration, Instant};

use axum::extract::{FromRef, FromRequestParts};
use axum::http::request::Parts;
use diesel::Connection;
use diesel::pg::PgConnection;
use diesel_async::AsyncPgConnection;
use diesel_async::pooled_connection::AsyncDieselConnectionManager;
use diesel_async::pooled_connection::deadpool::{Object, Pool};
use diesel_migrations::{EmbeddedMigrations, MigrationHarness, embed_migrations};

use crate::error::AppError;
use crate::startup::StartupError;

pub type DbPool = Pool<AsyncPgConnection>;

pub const MIGRATIONS: EmbeddedMigrations = embed_migrations!();

/// Diesel's `MigrationHarness` only runs against a sync connection, so this opens one plain
/// `PgConnection` just for the migration step. Shared by the dev-time `auto_migrate` flag and
/// the testcontainers integration harness.
pub fn run_pending_migrations(database_url: &str) -> Result<(), StartupError> {
    let mut conn = connect(database_url)?;
    conn.run_pending_migrations(MIGRATIONS)?;
    Ok(())
}

/// How long `connect` keeps retrying. Covers Postgres and cluster DNS still coming up, e.g.
/// after a node reboot, when the `migrate` and `seed` deploy steps start alongside the database.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(60);
const CONNECT_RETRY_INTERVAL: Duration = Duration::from_secs(2);

/// Opens a sync connection, retrying with a WARN line until `CONNECT_TIMEOUT` while the database
/// isn't reachable yet. Only the last failure becomes an error.
pub fn connect(database_url: &str) -> Result<PgConnection, StartupError> {
    let deadline = Instant::now() + CONNECT_TIMEOUT;
    loop {
        match PgConnection::establish(database_url) {
            Ok(conn) => return Ok(conn),
            Err(err) if Instant::now() < deadline => {
                tracing::warn!(error = %err, "database not reachable yet, retrying");
                std::thread::sleep(CONNECT_RETRY_INTERVAL);
            }
            Err(err) => return Err(err.into()),
        }
    }
}

pub fn build_pool(database_url: &str) -> DbPool {
    let manager = AsyncDieselConnectionManager::<AsyncPgConnection>::new(database_url);
    Pool::builder(manager).build().expect("failed to build database pool")
}

/// Request guard that pulls a connection out of the pool, mapping exhaustion to a 503.
pub struct DbConn(pub Object<AsyncPgConnection>);

impl Deref for DbConn {
    type Target = AsyncPgConnection;
    fn deref(&self) -> &Self::Target { &self.0 }
}

impl DerefMut for DbConn {
    fn deref_mut(&mut self) -> &mut Self::Target { &mut self.0 }
}

impl<S> FromRequestParts<S> for DbConn
where
    DbPool: FromRef<S>,
    S: Send + Sync,
{
    type Rejection = AppError;

    async fn from_request_parts(_parts: &mut Parts, state: &S) -> Result<Self, Self::Rejection> {
        let pool = DbPool::from_ref(state);
        let conn = pool.get().await.map_err(AppError::Pool)?;
        Ok(DbConn(conn))
    }
}
```

Usage in handlers: `mut conn: DbConn`, then `.get_result(&mut *conn).await?`.

## diesel.toml

```toml
[print_schema]
file = "src/db/schema.rs"
custom_type_derives = ["diesel::query_builder::QueryId"]

[migrations_directory]
dir = "migrations"
```

`custom_type_derives` is needed for PG enum types used with `diesel-derive-enum`.

## Migrations

Order: diesel's initial setup (from `diesel setup`), the collation, then tables in FK dependency order. Every migration gets a real
`down.sql`.

Case-insensitive collation (used instead of CITEXT):

```sql
-- up.sql
CREATE COLLATION case_insensitive (
    provider = icu,
    locale = 'und-u-ks-level2',
    deterministic = false
);
-- down.sql
DROP COLLATION case_insensitive;
```

`diesel setup` generates `00000000000000_diesel_initial_setup`, which defines
`diesel_manage_updated_at(regclass)`. Keep it as the first migration: every table registers its
`updated_at` trigger with it.

Users table, which every app gets:

```sql
CREATE TABLE users (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    username TEXT COLLATE case_insensitive NOT NULL UNIQUE,
    email TEXT COLLATE case_insensitive NOT NULL UNIQUE,
    password_hash TEXT NOT NULL,
    is_admin BOOLEAN NOT NULL DEFAULT false,
    token_generation INTEGER NOT NULL DEFAULT 0,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Sets updated_at on every UPDATE that doesn't set it explicitly.
SELECT diesel_manage_updated_at('users');
```

A resource with a PG enum, a row-shape CHECK, and query-shaped indexes:

```sql
CREATE TYPE item_kind AS ENUM ('text', 'link');
CREATE TYPE item_visibility AS ENUM ('draft', 'private', 'public');

CREATE TABLE items (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id UUID NOT NULL REFERENCES users (id),
    kind item_kind NOT NULL,
    status item_visibility NOT NULL DEFAULT 'public',
    text_content TEXT,
    url TEXT,
    metadata JSONB,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT items_payload_shape CHECK (
        (kind = 'text' AND text_content IS NOT NULL AND url IS NULL)
        OR
        (kind = 'link' AND url IS NOT NULL AND text_content IS NULL)
    )
);

SELECT diesel_manage_updated_at('items');

CREATE INDEX items_user_id_created_at_idx ON items (user_id, created_at DESC);
CREATE INDEX items_status_idx ON items (status);
```

Workflow: `diesel migration generate <name>` → edit → `diesel migration run` (reads
`DATABASE_URL`; export it in the shell for the CLI only, since the app itself never reads env)
→ commit the regenerated `src/db/schema.rs`. Run `diesel migration redo` to test `down.sql`.
