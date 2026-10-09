# Backend: authorization

There are three layers. Pick the coarsest one that is correct for each route.

1. **Identity**: `Session` vs `OptionalSession` in the handler signature (401 vs anonymous OK).
2. **Route group**: an admin-only router behind one `route_layer` middleware.
3. **Per object**: `Authorized<T, C>` for any row loaded by id whose access depends on its data
   (ownership, visibility). List endpoints don't use the wrapper. They authorize in their
   `WHERE` clause.

The type system catches a handler that forgot the check. Code review doesn't have to.

## src/authz.rs

```rust
use std::marker::PhantomData;
use std::ops::{Deref, DerefMut};

use crate::auth::Session;
use crate::error::AppError;
use crate::models::item::{Item, ItemVisibility};

/// Marker trait for the capability tags that parameterize `Authorized<T, C>`.
pub trait Capability {}

pub struct Read;
impl Capability for Read {}

pub struct Edit;
impl Capability for Edit {}

pub struct Delete;
impl Capability for Delete {}

/// A `T` that has passed an authorization check for capability `C`. The only way to produce one
/// is a per-resource `authorize_*` function below — `Authorized::new` is private to this module,
/// so a function signature that takes an `Authorized<T, C>` is a static guarantee the check ran.
pub struct Authorized<T, C: Capability> {
    inner: T,
    _cap: PhantomData<C>,
}

impl<T, C: Capability> Authorized<T, C> {
    fn new(inner: T) -> Self {
        Authorized { inner, _cap: PhantomData }
    }
}

impl<T, C: Capability> Deref for Authorized<T, C> {
    type Target = T;
    fn deref(&self) -> &T { &self.inner }
}

// Only Edit grants mutable access.
impl<T> DerefMut for Authorized<T, Edit> {
    fn deref_mut(&mut self) -> &mut T { &mut self.inner }
}

// Stronger capabilities imply Read.
impl<T> From<Authorized<T, Edit>> for Authorized<T, Read> {
    fn from(a: Authorized<T, Edit>) -> Self { Authorized::new(a.inner) }
}

impl<T> From<Authorized<T, Delete>> for Authorized<T, Read> {
    fn from(a: Authorized<T, Delete>) -> Self { Authorized::new(a.inner) }
}

pub fn authorize_item_read(
    session: Option<&Session>,
    item: Item,
) -> Result<Authorized<Item, Read>, AppError> {
    let visible = item.status == ItemVisibility::Public
        || session.is_some_and(|s| s.user_id == item.user_id)
        || session.is_some_and(|s| s.is_admin);
    if visible { Ok(Authorized::new(item)) } else { Err(AppError::Forbidden) }
}

pub fn authorize_item_edit(
    session: &Session,
    item: Item,
) -> Result<Authorized<Item, Edit>, AppError> {
    if item.user_id == session.user_id || session.is_admin {
        Ok(Authorized::new(item))
    } else {
        Err(AppError::Forbidden)
    }
}

pub fn authorize_item_delete(
    session: &Session,
    item: Item,
) -> Result<Authorized<Item, Delete>, AppError> {
    if item.user_id == session.user_id || session.is_admin {
        Ok(Authorized::new(item))
    } else {
        Err(AppError::Forbidden)
    }
}
```

Use in a handler (load → authorize → mutate through the wrapper → persist):

```rust
let existing: Item = items::table
    .find(id)
    .select(Item::as_select())
    .first(&mut *conn)
    .await
    .optional()?
    .ok_or(AppError::NotFound)?;

let mut authorized = authz::authorize_item_edit(&session, existing)?;
if let Some(new_status) = body.status {
    authorized.status = new_status;
}

diesel::update(items::table.find(authorized.id))
    .set(items::status.eq(authorized.status))
    .execute(&mut *conn)
    .await?;

Ok(Json((*authorized).clone()))
```

## Admin-only route group

```rust
use axum::extract::Request;
use axum::middleware::{self, Next};
use axum::response::Response;

pub fn router(state: AppState) -> axum::Router<AppState> {
    axum::Router::<AppState>::new()
        .add(list_things())
        .add(create_thing())
        .route_layer(middleware::from_fn_with_state(state, require_admin))
}

/// Route-tree-level gate — coarser than, and complementary to, per-object `Authorized<T, C>`
/// checks. Every route here is admin-only, so one gate covers all of them.
async fn require_admin(session: Session, request: Request, next: Next) -> Result<Response, AppError> {
    if !session.is_admin {
        return Err(AppError::Forbidden);
    }
    Ok(next.run(request).await)
}
```

`build_router` calls it as `.merge(routes::admin::router(state.clone()))`.

A possible extension: give `Capability` a `const KIND: &'static str` so 403s can log which
capability was denied. Add it only once something consumes it.
