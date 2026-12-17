use axum::{
    Json,
    http::StatusCode,
    response::{IntoResponse, Response},
};
use serde_json::json;

/// HTTP error type. Handlers return `Result<T, ApiError>`.
#[derive(Debug)]
pub struct ApiError(rpi_netmgr_core::Error);

impl From<rpi_netmgr_core::Error> for ApiError {
    fn from(err: rpi_netmgr_core::Error) -> Self {
        Self(err)
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        use rpi_netmgr_core::Error;
        let (status, message) = match &self.0 {
            Error::NotFound(_) => (StatusCode::NOT_FOUND, self.0.to_string()),
            Error::InvalidInput(_) => (StatusCode::BAD_REQUEST, self.0.to_string()),
            Error::Busy(_) => (StatusCode::CONFLICT, self.0.to_string()),
            // Fixed, safe messages from core (e.g. "no other connected
            // interface"); clients match on them.
            Error::Conflict(_) => (StatusCode::CONFLICT, self.0.to_string()),
            Error::Unauthorized => (StatusCode::UNAUTHORIZED, "unauthorized".to_string()),
            Error::Unavailable(_) => {
                // Details (D-Bus errors) stay in the log.
                tracing::warn!(error = %self.0, "backend unavailable");
                (
                    StatusCode::SERVICE_UNAVAILABLE,
                    "network service unavailable".to_string(),
                )
            }
            Error::Command(_) => {
                // Don't leak system command output to clients.
                tracing::error!(error = %self.0, "system command failed");
                (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "internal error".to_string(),
                )
            }
        };
        (status, Json(json!({ "error": message }))).into_response()
    }
}
