# Backend: models, routes, OpenAPI, feature flags

## models/item.rs

```rust
use chrono::{DateTime, Utc};
use diesel::prelude::*;
use diesel_derive_enum::DbEnum;
use serde::{Deserialize, Serialize};
use serde_json::Value as JsonValue;
use uuid::Uuid;

use crate::db::schema::items;

// Fixed value set → PG enum. `ExistingTypePath` points at the type diesel print-schema generated.
// Derive utoipa::ToSchema on enums that appear in request bodies.
#[derive(Debug, Clone, Copy, PartialEq, Eq, DbEnum, Serialize, Deserialize, utoipa::ToSchema)]
#[ExistingTypePath = "crate::db::schema::sql_types::ItemVisibility"]
#[serde(rename_all = "lowercase")]
pub enum ItemVisibility {
    Draft,
    Private,
    Public,
}

#[derive(Debug, Clone, Queryable, Selectable, Serialize)]
#[diesel(table_name = items)]
#[diesel(check_for_backend(diesel::pg::Pg))]
pub struct Item {
    pub id: Uuid,
    pub user_id: Uuid,
    pub status: ItemVisibility,
    pub text_content: Option<String>,
    pub metadata: Option<JsonValue>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

#[derive(Debug, Insertable)]
#[diesel(table_name = items)]
pub struct NewItem {
    pub user_id: Uuid,
    pub status: ItemVisibility,
    pub text_content: Option<String>,
    pub metadata: Option<JsonValue>,
}

#[derive(Debug, Deserialize, utoipa::ToSchema)]
pub struct CreateItemRequest {
    #[serde(default = "default_visibility")]
    pub status: ItemVisibility,
    #[serde(default)]
    pub text_content: Option<String>,
}

fn default_visibility() -> ItemVisibility {
    ItemVisibility::Public
}

#[derive(Debug, Deserialize, utoipa::ToSchema)]
pub struct UpdateItemRequest {
    pub status: Option<ItemVisibility>,
    pub text_content: Option<String>,
}
```

Use `#[serde(flatten)]` to extend a row with computed fields for a response:

```rust
#[derive(Serialize)]
struct ItemDetail {
    #[serde(flatten)]
    item: Item,
    has_something: bool,
}
```

## src/api_types.rs

```rust
use serde::Deserialize;
use uuid::Uuid;

/// `axum_openapi3`'s `#[endpoint]` macro needs every `Path<T>` parameter's `T` to implement
/// `utoipa::PartialSchema` directly — a bare `uuid::Uuid` doesn't. This newtype exists purely to
/// satisfy that macro.
#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(transparent)]
pub struct UuidParam(pub Uuid);

impl utoipa::PartialSchema for UuidParam {
    fn schema() -> utoipa::openapi::RefOr<utoipa::openapi::schema::Schema> {
        <String as utoipa::PartialSchema>::schema()
    }
}
```

## routes/items.rs

```rust
use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::Json;
use axum_openapi3::{endpoint, AddRoute};
use diesel::prelude::*;
use diesel_async::RunQueryDsl;

use crate::AppState;
use crate::api_types::UuidParam;
use crate::auth::session::{OptionalSession, Session};
use crate::authz;
use crate::db::DbConn;
use crate::db::schema::items;
use crate::error::AppError;
use crate::models::item::{CreateItemRequest, Item, ItemVisibility, NewItem};

pub fn router() -> axum::Router<AppState> {
    axum::Router::new()
        .add(list_public())
        .add(get_item())
        .add(create())
        .add(delete_item())
}

// Full absolute path in every #[endpoint]; build_router uses .merge(), never .nest().
#[endpoint(method = "GET", path = "/api/items", description = "Public items")]
async fn list_public(
    State(_state): State<AppState>,
    mut conn: DbConn,
) -> Result<Json<Vec<Item>>, AppError> {
    // List endpoints authorize via WHERE — no Authorized<T, C> wrapper.
    let rows = items::table
        .filter(items::status.eq(ItemVisibility::Public))
        .order(items::created_at.desc())
        .select(Item::as_select())
        .load(&mut *conn)
        .await?;
    Ok(Json(rows))
}

#[endpoint(method = "GET", path = "/api/items/{id}", description = "One item")]
async fn get_item(
    State(_state): State<AppState>,
    Path(UuidParam(id)): Path<UuidParam>,
    OptionalSession(session): OptionalSession,
    mut conn: DbConn,
) -> Result<Json<Item>, AppError> {
    let item: Item = items::table
        .find(id)
        .select(Item::as_select())
        .first(&mut *conn)
        .await
        .optional()?
        .ok_or(AppError::NotFound)?;
    let authorized = authz::authorize_item_read(session.as_ref(), item)?;
    Ok(Json((*authorized).clone()))
}

#[endpoint(method = "POST", path = "/api/items", description = "Create an item")]
async fn create(
    State(_state): State<AppState>,
    session: Session,
    mut conn: DbConn,
    Json(body): Json<CreateItemRequest>,
) -> Result<Json<Item>, AppError> {
    // Validate shape up front with a specific 400; the DB CHECK constraint is the backstop.
    let new_item = NewItem {
        user_id: session.user_id,
        status: body.status,
        text_content: body.text_content,
        metadata: None,
    };
    let item: Item = diesel::insert_into(items::table)
        .values(&new_item)
        .returning(Item::as_returning())
        .get_result(&mut *conn)
        .await?;
    Ok(Json(item))
}

#[endpoint(method = "DELETE", path = "/api/items/{id}", description = "Delete an item (owner or admin)")]
async fn delete_item(
    State(_state): State<AppState>,
    Path(UuidParam(id)): Path<UuidParam>,
    session: Session,
    mut conn: DbConn,
) -> Result<StatusCode, AppError> {
    let existing: Item = items::table
        .find(id)
        .select(Item::as_select())
        .first(&mut *conn)
        .await
        .optional()?
        .ok_or(AppError::NotFound)?;
    let authorized = authz::authorize_item_delete(&session, existing)?;
    diesel::delete(items::table.find(authorized.id)).execute(&mut *conn).await?;
    Ok(StatusCode::NO_CONTENT)
}
```

Notes:
- Query params use `Query<T>` with `#[derive(Deserialize, utoipa::IntoParams)]`.
- axum can't register two different dynamic captures at the same depth (`/{date}` and `/{id}`).
  Merge them into one handler that tries each parse in turn.
- For an existence flag ("has the user done X"), use `diesel::dsl::exists(...)` rather than
  counting or uniqueness constraints.
- Randomized ordering: `.order(diesel::dsl::sql::<diesel::sql_types::Bool>("random()"))`. Its
  perf caveat (full sort) is acceptable at small scale. Note that in the code.

## Calling external HTTP APIs

- Use the shared `state.http_client` and an endpoint taken from `state.config`, never hard-coded.
- When a request's URL carries a secret (an API key in the query string), pass any
  `reqwest::Error` through `e.without_url()` before logging, storing or returning it. Its
  `Display` includes the full URL, and so the key.
- Decide how upstream failures degrade. Prefer storing `NULL` metadata and logging over failing
  the user's write. Cache fetched results on the row (JSONB) when they are fetched once and
  never refreshed.

## Cargo feature-gated routes

```rust
// routes/mod.rs
#[cfg(feature = "some_feature")]
pub mod some_feature;

// lib.rs build_router
#[cfg(feature = "some_feature")]
let router = router.merge(routes::some_feature::router());
```

The migration and table still exist when the feature is off. Only the routes and module are
gated. Integration tests cover both states (`#[cfg(not(feature = ...))]` asserting 404, and
`#[cfg(feature = ...)]` running the flow).
