use std::{fmt, net::Ipv4Addr, time::Duration};

use axum::{
    Json, Router,
    extract::{Path, State, rejection::JsonRejection},
    http::StatusCode,
    middleware,
    response::{IntoResponse, Response},
    routing::{get, post},
};
use rpi_netmgr_core::{
    ServiceInfo,
    discovery::current_net_info,
    wifi::{ConnectRequest, InterfaceStatus, Operation, WifiNetwork},
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use tower_http::{timeout::TimeoutLayer, trace::TraceLayer};

use crate::{auth::require_bearer, config::read_hostname, error::ApiError, state::AppState};

/// Builds the full application router.
pub fn app(state: AppState) -> Router {
    Router::new()
        .nest("/api/v1", api_v1(state.clone()))
        .layer((
            TraceLayer::new_for_http(),
            TimeoutLayer::with_status_code(StatusCode::REQUEST_TIMEOUT, Duration::from_secs(30)),
        ))
        .with_state(state)
}

/// `/api/v1`: `/health` is public; everything else needs the bearer token.
fn api_v1(state: AppState) -> Router<AppState> {
    let protected = Router::new()
        .route("/network", get(network))
        .route("/wifi/{iface}/networks", get(wifi_networks))
        .route("/wifi/{iface}/connect", post(wifi_connect))
        .route("/wifi/{iface}/free", post(wifi_free))
        .route("/wifi/{iface}/unfree", post(wifi_unfree))
        // `route_layer`: unknown paths stay 404 instead of turning into 401.
        .route_layer(middleware::from_fn_with_state(state, require_bearer));
    Router::new().route("/health", get(health)).merge(protected)
}

async fn health() -> Json<ServiceInfo> {
    Json(ServiceInfo::current())
}

/// `GET /network` response.
#[derive(Debug, Serialize)]
struct NetworkResponse {
    hostname: Option<String>,
    version: &'static str,
    primary_ip: Option<Ipv4Addr>,
    port: u16,
    interfaces: Vec<InterfaceStatus>,
}

async fn network(State(state): State<AppState>) -> Result<Json<NetworkResponse>, ApiError> {
    let interfaces = state.wifi.interfaces().await?;
    let bind_addr = state.bind_addr;
    let iface = state.ble_iface.clone();
    // Interface enumeration and the hostname file read are blocking I/O.
    let (hostname, info) = tokio::task::spawn_blocking(move || {
        let hostname = read_hostname()
            .map(|h| h.trim().to_owned())
            .filter(|h| !h.is_empty());
        (hostname, current_net_info(bind_addr, iface.as_deref()))
    })
    .await
    .map_err(|e| rpi_netmgr_core::Error::Command(format!("network info task failed: {e}")))?;
    Ok(Json(NetworkResponse {
        hostname,
        version: info.version,
        primary_ip: info.ip,
        port: info.port,
        interfaces,
    }))
}

#[derive(Debug, Serialize)]
struct NetworksResponse {
    networks: Vec<WifiNetwork>,
}

async fn wifi_networks(
    State(state): State<AppState>,
    Path(iface): Path<String>,
) -> Result<Json<NetworksResponse>, ApiError> {
    let networks = state.wifi.scan(&iface).await?;
    Ok(Json(NetworksResponse { networks }))
}

/// `POST /wifi/{iface}/connect` body. `Debug` hides the password.
#[derive(Deserialize)]
struct ConnectBody {
    ssid: String,
    #[serde(default)]
    password: Option<String>,
}

impl fmt::Debug for ConnectBody {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ConnectBody")
            .field("ssid", &self.ssid)
            .field("password", &self.password.as_ref().map(|_| "<redacted>"))
            .finish()
    }
}

#[derive(Debug, Serialize)]
struct OperationResponse {
    operation: Operation,
}

async fn wifi_connect(
    State(state): State<AppState>,
    Path(iface): Path<String>,
    body: Result<Json<ConnectBody>, JsonRejection>,
) -> Result<Response, ApiError> {
    let Json(body) = match body {
        Ok(body) => body,
        // Never echo serde's message: it can quote parts of the body.
        Err(rejection) => return Ok(bad_body(&rejection)),
    };
    let req = ConnectRequest::new(body.ssid, body.password)?;
    let started = state.wifi.start_connect(&iface, req).await?;
    tokio::spawn(started.task);
    Ok((
        StatusCode::ACCEPTED,
        Json(OperationResponse {
            operation: started.operation,
        }),
    )
        .into_response())
}

/// `POST /wifi/{iface}/free` and `/unfree` response.
#[derive(Debug, Serialize)]
struct InterfaceResponse {
    interface: InterfaceStatus,
}

/// `POST /wifi/{iface}/free`: disconnects `iface` and keeps it from
/// autoconnecting. Takes no body (any body is ignored).
async fn wifi_free(
    State(state): State<AppState>,
    Path(iface): Path<String>,
) -> Result<Json<InterfaceResponse>, ApiError> {
    let interface = state.wifi.free(&iface).await?;
    Ok(Json(InterfaceResponse { interface }))
}

/// `POST /wifi/{iface}/unfree`: makes `iface` usable again. Takes no body
/// (any body is ignored).
async fn wifi_unfree(
    State(state): State<AppState>,
    Path(iface): Path<String>,
) -> Result<Json<InterfaceResponse>, ApiError> {
    let interface = state.wifi.unfree(&iface).await?;
    Ok(Json(InterfaceResponse { interface }))
}

fn bad_body(rejection: &JsonRejection) -> Response {
    let (status, message) = match rejection {
        JsonRejection::MissingJsonContentType(_) => (
            StatusCode::UNSUPPORTED_MEDIA_TYPE,
            "expected Content-Type: application/json",
        ),
        // E.g. body too large (413) or unreadable.
        JsonRejection::BytesRejection(r) => (r.status(), "could not read request body"),
        // Syntax errors and wrong/missing fields.
        _ => (
            StatusCode::BAD_REQUEST,
            "body must be JSON: {\"ssid\": string, \"password\": string | null}",
        ),
    };
    (status, Json(json!({ "error": message }))).into_response()
}
