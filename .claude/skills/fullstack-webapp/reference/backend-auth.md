# Backend: authentication (PASETO cookies, argon2id, session guards)

Model: a 15-min access token plus a 30-day refresh token, both PASETO v4.local (symmetric and
encrypted), in HttpOnly+Secure cookies. Both carry `users.token_generation`. `logout-all`
increments it, so every outstanding refresh token stops working at the next `/refresh`. Access
tokens are not checked against the DB (stateless), so revocation takes effect within 15 min.

## src/auth/mod.rs

```rust
pub mod password;
pub mod paseto;
pub mod session;

pub use session::{OptionalSession, Session};
```

## src/auth/paseto.rs

Every token carries a `pur` (purpose) claim, and decoding checks it. Without it, any token the
app issues with a `sub` would also pass as an access token, such as a refresh token or a
short-lived token for some flow.

```rust
use base64::Engine;
use chrono::{Duration, Utc};
use rusty_paseto::Error as PasetoError;
use rusty_paseto::prelude::*;
use uuid::Uuid;

use crate::error::AppError;
use crate::startup::StartupError;

pub struct PasetoKey(PasetoSymmetricKey<V4, Local>);

impl PasetoKey {
    pub fn from_base64(encoded: &str) -> Result<Self, StartupError> {
        let bytes = base64::engine::general_purpose::STANDARD.decode(encoded)?;
        let key_bytes: [u8; 32] = bytes
            .as_slice()
            .try_into()
            .map_err(|_| StartupError::PasetoKeyLength(bytes.len()))?;
        Ok(PasetoKey(PasetoSymmetricKey::<V4, Local>::from(Key::from(key_bytes))))
    }
}

/// Every token carries a purpose claim so one kind can never be replayed as another.
const ACCESS_PURPOSE: &str = "access";
const REFRESH_PURPOSE: &str = "refresh";

pub struct AccessClaims {
    pub user_id: Uuid,
    pub token_generation: i32,
    pub is_admin: bool,
}

pub struct RefreshClaims {
    pub user_id: Uuid,
    pub token_generation: i32,
}

/// How far behind the issuer's clock a verifier's may be. `PasetoBuilder::default()` sets `nbf`
/// to the instant of issue, so any backwards clock step (NTP, VM time sync) or skew between
/// servers would reject a token issued a moment ago.
const CLOCK_LEEWAY: Duration = Duration::minutes(1);

fn not_before() -> Result<NotBeforeClaim, AppError> {
    NotBeforeClaim::try_from((Utc::now() - CLOCK_LEEWAY).to_rfc3339())
        .map_err(paseto_err("setting not-before claim"))
}

fn paseto_err<E: Into<PasetoError>>(context: &'static str) -> impl Fn(E) -> AppError {
    move |e| AppError::Paseto { context, source: e.into() }
}

pub fn encode_access_token(key: &PasetoKey, claims: &AccessClaims) -> Result<String, AppError> {
    const CTX: &str = "encoding access token";
    let exp = (Utc::now() + Duration::minutes(15)).to_rfc3339();
    let user_id = claims.user_id.to_string();
    PasetoBuilder::<V4, Local>::default()
        .set_claim(ExpirationClaim::try_from(exp).map_err(paseto_err(CTX))?)
        .set_claim(not_before()?)
        .set_claim(SubjectClaim::from(user_id.as_str()))
        .set_claim(CustomClaim::new("pur", ACCESS_PURPOSE).map_err(paseto_err(CTX))?)
        .set_claim(CustomClaim::new("gen", claims.token_generation).map_err(paseto_err(CTX))?)
        .set_claim(CustomClaim::new("adm", claims.is_admin).map_err(paseto_err(CTX))?)
        .build(&key.0)
        .map_err(paseto_err(CTX))
}

// encode_refresh_token: same (including `not_before()`), Duration::days(30), REFRESH_PURPOSE,
// no "adm" claim. Every token the app builds sets `not_before()`.

/// Parses a token and checks its purpose. Any failure (bad key, expired, garbage, wrong purpose)
/// is a 401, not a 500.
fn parse(key: &PasetoKey, token: &str, purpose: &str) -> Result<serde_json::Value, AppError> {
    let json = PasetoParser::<V4, Local>::default().parse(token, &key.0).map_err(|e| {
        tracing::debug!(error = %e, purpose, "token failed to parse");
        AppError::Unauthorized
    })?;
    if json["pur"].as_str() != Some(purpose) {
        return Err(AppError::Unauthorized);
    }
    Ok(json)
}

fn subject(json: &serde_json::Value) -> Result<Uuid, AppError> {
    json["sub"]
        .as_str()
        .and_then(|s| Uuid::parse_str(s).ok())
        .ok_or(AppError::Unauthorized)
}

pub fn decode_access_token(key: &PasetoKey, token: &str) -> Result<AccessClaims, AppError> {
    let json = parse(key, token, ACCESS_PURPOSE)?;
    Ok(AccessClaims {
        user_id: subject(&json)?,
        token_generation: json["gen"].as_i64().ok_or(AppError::Unauthorized)? as i32,
        is_admin: json["adm"].as_bool().ok_or(AppError::Unauthorized)?,
    })
}

// decode_refresh_token: parse(key, token, REFRESH_PURPOSE), minus "adm".
```

When an app needs short-lived tokens for a flow, add an enum of purposes and a generic
`encode_payload` / `decode_payload<T>` pair. Examples are OAuth state, a magic link, and a
pending sign-up waiting for an email. The pair puts a serde payload in a `dat` claim and checks
`pur` through the same `parse`. Such tokens are stateless, so they need no table and no cleanup.

Without the `nbf` leeway, tokens fail with "cannot be used before" whenever the clock steps
back. This showed up as flaky 401s right after login, in integration tests under load on WSL,
and would show up in production after an NTP correction or across servers with skewed clocks.

Unit tests to include:
- access and refresh round-trips;
- the decoded `nbf` is at least ~a minute in the past (the leeway is there);
- a refresh token rejected as an access token (wrong purpose);
- a token from a different key rejected;
- an expired token rejected;
- garbage rejected;
- a key that isn't 32 bytes is a `StartupError`.

Build test keys with `base64::engine::general_purpose::STANDARD.encode([7u8; 32])`.

## src/auth/password.rs

```rust
use argon2::password_hash::phc::PasswordHash;
use argon2::password_hash::{PasswordHasher, PasswordVerifier};
use argon2::Argon2;

use crate::error::AppError;

pub fn hash_password(password: &str) -> Result<String, AppError> {
    Argon2::default()
        .hash_password(password.as_bytes())
        .map(|hash| hash.to_string())
        .map_err(|source| AppError::PasswordHash { context: "hashing password", source: Box::new(source) })
}

pub fn verify_password(password: &str, hash: &str) -> Result<bool, AppError> {
    // `PasswordHash::new` and `Argon2::hash_password` return different, unrelated error types —
    // hence the boxed `dyn Error` source on `AppError::PasswordHash`.
    let parsed_hash = PasswordHash::new(hash).map_err(|source| AppError::PasswordHash {
        context: "parsing stored password hash",
        source: Box::new(source),
    })?;
    Ok(Argon2::default().verify_password(password.as_bytes(), &parsed_hash).is_ok())
}
```

Tests: a correct password verifies, a wrong one is rejected, and hashing the same password twice
gives different salts.

## src/auth/session.rs: request guards

```rust
use std::convert::Infallible;
use std::sync::Arc;

use axum::extract::{FromRef, FromRequestParts};
use axum::http::request::Parts;
use tower_cookies::Cookies;
use uuid::Uuid;

use super::paseto::{self, PasetoKey};
use crate::error::AppError;

pub const ACCESS_TOKEN_COOKIE: &str = "access_token";
pub const REFRESH_TOKEN_COOKIE: &str = "refresh_token";

/// Request guard: decrypts/validates the PASETO access-token cookie. Extraction fails with 401
/// if missing, expired or invalid — a handler taking `Session` is statically guaranteed a valid
/// identity by the time its body runs.
pub struct Session {
    pub user_id: Uuid,
    pub is_admin: bool,
    pub token_generation: i32,
}

/// Same decoding, but infallible: `None` instead of rejecting, for routes that must stay
/// reachable anonymously (and may personalize when logged in).
pub struct OptionalSession(pub Option<Session>);

impl<S> FromRequestParts<S> for Session
where
    Arc<PasetoKey>: FromRef<S>,
    S: Send + Sync,
{
    type Rejection = AppError;

    async fn from_request_parts(parts: &mut Parts, state: &S) -> Result<Self, Self::Rejection> {
        let cookies = Cookies::from_request_parts(parts, state)
            .await
            .map_err(|_| AppError::Unauthorized)?;
        let token = cookies.get(ACCESS_TOKEN_COOKIE).ok_or(AppError::Unauthorized)?;
        let key = Arc::<PasetoKey>::from_ref(state);
        let claims = paseto::decode_access_token(&key, token.value())?;
        Ok(Session {
            user_id: claims.user_id,
            is_admin: claims.is_admin,
            token_generation: claims.token_generation,
        })
    }
}

impl<S> FromRequestParts<S> for OptionalSession
where
    Arc<PasetoKey>: FromRef<S>,
    S: Send + Sync,
{
    type Rejection = Infallible;

    async fn from_request_parts(parts: &mut Parts, state: &S) -> Result<Self, Self::Rejection> {
        match Session::from_request_parts(parts, state).await {
            Ok(session) => Ok(OptionalSession(Some(session))),
            Err(_) => Ok(OptionalSession(None)),
        }
    }
}
```

## models/user.rs: never serialize the row

```rust
#[derive(Debug, Clone, Queryable, Selectable)]
#[diesel(table_name = users)]
#[diesel(check_for_backend(diesel::pg::Pg))]
pub struct User {
    pub id: Uuid,
    pub username: String,
    pub email: String,
    pub password_hash: String,
    pub is_admin: bool,
    pub token_generation: i32,
    pub created_at: chrono::DateTime<chrono::Utc>,
    pub updated_at: chrono::DateTime<chrono::Utc>,
}

#[derive(Debug, Insertable)]
#[diesel(table_name = users)]
pub struct NewUser { pub username: String, pub email: String, pub password_hash: String }

#[derive(Debug, Deserialize, utoipa::ToSchema)]
pub struct RegisterRequest { pub username: String, pub email: String, pub password: String }

#[derive(Debug, Deserialize, utoipa::ToSchema)]
pub struct LoginRequest { pub username: String, pub password: String }

#[derive(Debug, Serialize, utoipa::ToSchema)]
pub struct UserResponse { pub id: Uuid, pub username: String, pub is_admin: bool }

impl From<User> for UserResponse {
    fn from(u: User) -> Self {
        UserResponse { id: u.id, username: u.username, is_admin: u.is_admin }
    }
}
```

## routes/auth.rs

Endpoints: `POST /api/auth/{register,login,refresh,logout,logout-all}` and `GET /api/auth/me`.
They all return `UserResponse` or `()`. Register maps `UniqueViolation` to specific 409s (see
backend-errors-db.md). Login with an unknown user or a wrong password is the same 401.

```rust
#[endpoint(method = "POST", path = "/api/auth/refresh", description = "Rotate the access/refresh token pair")]
async fn refresh(
    State(state): State<AppState>,
    mut conn: DbConn,
    cookies: Cookies,
) -> Result<Json<UserResponse>, AppError> {
    let token = cookies.get(REFRESH_TOKEN_COOKIE).ok_or(AppError::Unauthorized)?;
    let claims = paseto::decode_refresh_token(&state.paseto_key, token.value())?;

    use crate::db::schema::users::dsl::*;
    let user: User = users
        .filter(id.eq(claims.user_id))
        .select(User::as_select())
        .first(&mut *conn)
        .await
        .optional()?
        .ok_or(AppError::Unauthorized)?;

    if user.token_generation != claims.token_generation {
        return Err(AppError::Unauthorized); // revoked by logout-all
    }

    issue_tokens(&state, &cookies, &user)?;
    Ok(Json(user.into()))
}

#[endpoint(method = "POST", path = "/api/auth/logout-all", description = "Revoke all sessions by bumping token_generation")]
async fn logout_all(
    State(state): State<AppState>,
    session: Session,
    mut conn: DbConn,
    cookies: Cookies,
) -> Result<(), AppError> {
    use crate::db::schema::users::dsl::*;
    diesel::update(users.filter(id.eq(session.user_id)))
        .set(token_generation.eq(token_generation + 1))
        .execute(&mut *conn)
        .await?;
    clear_cookies(&cookies, &state.config.cookie_domain);
    Ok(())
}

fn issue_tokens(state: &AppState, cookies: &Cookies, user: &User) -> Result<(), AppError> {
    let access = paseto::encode_access_token(&state.paseto_key, &AccessClaims {
        user_id: user.id, token_generation: user.token_generation, is_admin: user.is_admin,
    })?;
    let refresh = paseto::encode_refresh_token(&state.paseto_key, &RefreshClaims {
        user_id: user.id, token_generation: user.token_generation,
    })?;

    cookies.add(
        Cookie::build((ACCESS_TOKEN_COOKIE, access))
            .http_only(true)
            .secure(true)
            .same_site(SameSite::Lax)
            .path("/")
            .domain(state.config.cookie_domain.clone())
            .max_age(TimeDuration::minutes(15))
            .build(),
    );
    cookies.add(
        Cookie::build((REFRESH_TOKEN_COOKIE, refresh))
            .http_only(true)
            .secure(true)
            .same_site(SameSite::Strict)
            .path("/api/auth/refresh") // only ever sent to the refresh endpoint
            .domain(state.config.cookie_domain.clone())
            .max_age(TimeDuration::days(30))
            .build(),
    );
    Ok(())
}

fn clear_cookies(cookies: &Cookies, cookie_domain: &str) {
    // Path + domain must match what was set, or the browser won't remove them.
    cookies.remove(Cookie::build((ACCESS_TOKEN_COOKIE, "")).path("/").domain(cookie_domain.to_string()).build());
    cookies.remove(Cookie::build((REFRESH_TOKEN_COOKIE, "")).path("/api/auth/refresh").domain(cookie_domain.to_string()).build());
}
```

Imports used: `cookie::SameSite`, `time::Duration as TimeDuration`,
`tower_cookies::{Cookie, Cookies}`.

There is no admin bootstrap route. Promote the first admin with
`UPDATE users SET is_admin = true WHERE username = '...';` and document that in the README.
