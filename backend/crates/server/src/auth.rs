//! Bearer-token authentication for the HTTP API.

use axum::{
    extract::{Request, State},
    http::{HeaderMap, header::AUTHORIZATION},
    middleware::Next,
    response::{IntoResponse, Response},
};
use rpi_netmgr_core::{Error, token::ApiToken};

use crate::{error::ApiError, state::AppState};

/// Middleware: lets the request through only with
/// `Authorization: Bearer <token>` matching the API token (compared in
/// constant time). Otherwise 401 `{"error":"unauthorized"}`.
pub async fn require_bearer(
    State(state): State<AppState>,
    request: Request,
    next: Next,
) -> Response {
    if is_authorized(request.headers(), &state.token) {
        next.run(request).await
    } else {
        ApiError::from(Error::Unauthorized).into_response()
    }
}

/// Whether `headers` carry a valid bearer token. The scheme is
/// case-insensitive (RFC 7235); the token is compared exactly.
fn is_authorized(headers: &HeaderMap, token: &ApiToken) -> bool {
    let Some(value) = headers.get(AUTHORIZATION).and_then(|v| v.to_str().ok()) else {
        return false;
    };
    let Some((scheme, credentials)) = value.split_once(' ') else {
        return false;
    };
    scheme.eq_ignore_ascii_case("bearer") && token.verify(credentials.trim())
}
