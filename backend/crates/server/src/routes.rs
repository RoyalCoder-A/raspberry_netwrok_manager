use std::{fmt, net::Ipv4Addr, time::Duration};

use axum::{
    Json, Router,
    extract::{DefaultBodyLimit, Path, State, rejection::JsonRejection},
    http::StatusCode,
    middleware,
    response::{IntoResponse, Response},
    routing::{get, patch, post},
};
use rpi_netmgr_core::{
    ServiceInfo,
    discovery::current_net_info,
    vpn::{self, CreateVpn, Created, UpdateVpn, VpnConfig, VpnList},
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
        // Only `POST /vpn` reads a body here; the limit covers a maximal
        // config plus JSON escaping and the other fields.
        .route(
            "/vpn",
            get(vpn_list)
                .post(vpn_create)
                .layer(DefaultBodyLimit::max(VPN_CREATE_BODY_LIMIT)),
        )
        .route("/vpn/{id}", patch(vpn_update).delete(vpn_delete))
        .route("/vpn/{id}/connect", post(vpn_connect))
        .route("/vpn/{id}/disconnect", post(vpn_disconnect))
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
        Err(rejection) => return Ok(bad_body(&rejection, WIFI_CONNECT_SHAPE)),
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

// ---------------------------------------------------------------------------
// VPN
//
// Over HTTP only (uploading a config over BLE is impractical). Request bodies
// hold config text (keys) and passwords: they are never logged, and their
// `Debug` impls in core redact them. Core's create/update/connect/
// disconnect/delete do a few small `fsync`ed file writes inline; that is
// accepted on the multi-threaded runtime (as documented on `VpnService`).
// ---------------------------------------------------------------------------

/// Body limit of `POST /vpn`: a config of up to
/// [`vpn::CONFIG_MAX_BYTES`] (256 KiB) plus JSON escaping and other fields.
const VPN_CREATE_BODY_LIMIT: usize = 512 * 1024;

/// Generic hint for malformed VPN request bodies (never serde's message).
const VPN_BODY_SHAPE: &str = "body must be a JSON object with the documented VPN fields";

/// `{"config": VpnConfig}` (PATCH, connect, disconnect).
#[derive(Debug, Serialize)]
struct VpnConfigResponse {
    config: VpnConfig,
}

/// Parses the `{id}` path segment: 1–[`vpn::MAX_CONFIGS`], else 404 with a
/// generic message (the segment is never echoed).
fn vpn_id(raw: &str) -> Result<u8, ApiError> {
    raw.parse::<u8>()
        .ok()
        .filter(|id| (1..=vpn::MAX_CONFIGS).contains(id))
        .ok_or_else(|| rpi_netmgr_core::Error::NotFound("VPN config".into()).into())
}

/// `GET /vpn`: every stored config with its live state.
async fn vpn_list(State(state): State<AppState>) -> Result<Json<VpnList>, ApiError> {
    Ok(Json(state.vpn.list().await?))
}

/// `POST /vpn`: uploads a config. 201 `{"config","ignored"}`.
async fn vpn_create(
    State(state): State<AppState>,
    body: Result<Json<CreateVpn>, JsonRejection>,
) -> Result<Response, ApiError> {
    let Json(body) = match body {
        Ok(body) => body,
        Err(rejection) => return Ok(bad_body(&rejection, VPN_BODY_SHAPE)),
    };
    let created: Created = state.vpn.create(body).await?;
    Ok((StatusCode::CREATED, Json(created)).into_response())
}

/// `PATCH /vpn/{id}`: renames and/or changes credentials or proxy
/// (omitted = unchanged, `null` = remove). 200 `{"config"}`.
async fn vpn_update(
    State(state): State<AppState>,
    Path(id): Path<String>,
    body: Result<Json<UpdateVpn>, JsonRejection>,
) -> Result<Response, ApiError> {
    let id = vpn_id(&id)?;
    let Json(body) = match body {
        Ok(body) => body,
        Err(rejection) => return Ok(bad_body(&rejection, VPN_BODY_SHAPE)),
    };
    let config = state.vpn.update(id, body).await?;
    Ok(Json(VpnConfigResponse { config }).into_response())
}

/// `POST /vpn/{id}/connect`: marks the config autoconnect and starts its
/// tunnel. 202 `{"config"}` (usually still `connecting`). Takes no body.
async fn vpn_connect(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<Response, ApiError> {
    let id = vpn_id(&id)?;
    let config = state.vpn.connect(id).await?;
    Ok((StatusCode::ACCEPTED, Json(VpnConfigResponse { config })).into_response())
}

/// `POST /vpn/{id}/disconnect`: clears autoconnect and stops the tunnel.
/// 200 `{"config"}`. Takes no body.
async fn vpn_disconnect(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<Json<VpnConfigResponse>, ApiError> {
    let id = vpn_id(&id)?;
    let config = state.vpn.disconnect(id).await?;
    Ok(Json(VpnConfigResponse { config }))
}

/// `DELETE /vpn/{id}`: stops the tunnel and removes the config. 204.
async fn vpn_delete(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<StatusCode, ApiError> {
    let id = vpn_id(&id)?;
    state.vpn.delete(id).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// Generic hint for malformed `POST /wifi/{iface}/connect` bodies.
const WIFI_CONNECT_SHAPE: &str =
    "body must be JSON: {\"ssid\": string, \"password\": string | null}";

/// Response for a rejected JSON body. Never echoes serde's message (it can
/// quote parts of the body, e.g. passwords); `shape` is a fixed hint.
fn bad_body(rejection: &JsonRejection, shape: &'static str) -> Response {
    let (status, message) = match rejection {
        JsonRejection::MissingJsonContentType(_) => (
            StatusCode::UNSUPPORTED_MEDIA_TYPE,
            "expected Content-Type: application/json",
        ),
        JsonRejection::BytesRejection(r) if r.status() == StatusCode::PAYLOAD_TOO_LARGE => {
            (r.status(), "request body too large")
        }
        // Unreadable body.
        JsonRejection::BytesRejection(r) => (r.status(), "could not read request body"),
        // Syntax errors and wrong/missing fields.
        _ => (StatusCode::BAD_REQUEST, shape),
    };
    (status, Json(json!({ "error": message }))).into_response()
}
