use std::{fmt, net::Ipv4Addr, str::FromStr, sync::Arc, time::Duration};

use axum::{
    Json, Router,
    extract::{DefaultBodyLimit, Path, Request, State, rejection::JsonRejection},
    http::{Method, StatusCode},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::{get, patch, post, put},
};
use rpi_netmgr_core::{
    ServiceInfo,
    discovery::current_net_info,
    hotspot::{Client, Hotspot, HotspotList, HotspotRequest, MacAddr},
    reset::{ResetCategory, ResetRequest},
    routing::{self, ReorderRequest, Route, RouteList, RouteRequest},
    vpn::{self, CreateVpn, Created, UpdateVpn, VpnConfig, VpnList},
    wifi::{ConnectRequest, InterfaceStatus, Operation, WifiNetwork},
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use tower_http::{timeout::TimeoutLayer, trace::TraceLayer};

use crate::{
    auth::require_bearer,
    config::read_hostname,
    error::ApiError,
    state::{AppState, ResetState, aborted_report},
};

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
/// While a reset runs, every route except `/reset` answers mutating
/// requests with 409 (the reset gate, checked after the token).
fn api_v1(state: AppState) -> Router<AppState> {
    let gated = Router::new()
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
        .route("/hotspot", get(hotspot_list))
        .route(
            "/hotspot/{iface}",
            put(hotspot_configure)
                .delete(hotspot_delete)
                .layer(DefaultBodyLimit::max(HOTSPOT_BODY_LIMIT)),
        )
        .route("/hotspot/{iface}/enable", post(hotspot_enable))
        .route("/hotspot/{iface}/disable", post(hotspot_disable))
        .route("/hotspot/{iface}/clients", get(hotspot_clients))
        .route("/hotspot/{iface}/clients/{mac}/block", post(hotspot_block))
        .route(
            "/hotspot/{iface}/clients/{mac}/unblock",
            post(hotspot_unblock),
        )
        // The static `/routes/order` wins over `/routes/{id}` in axum's
        // router (static segments match first), so `PUT /routes/order` is
        // never parsed as an id.
        .route(
            "/routes",
            get(routes_list)
                .post(routes_create)
                .layer(DefaultBodyLimit::max(ROUTES_BODY_LIMIT)),
        )
        .route(
            "/routes/order",
            put(routes_reorder).layer(DefaultBodyLimit::max(ROUTES_BODY_LIMIT)),
        )
        .route(
            "/routes/{id}",
            put(routes_update)
                .delete(routes_delete)
                .layer(DefaultBodyLimit::max(ROUTES_BODY_LIMIT)),
        )
        .route("/routes/{id}/enable", post(routes_enable))
        .route("/routes/{id}/disable", post(routes_disable))
        // Only the routes above are gated; `/reset` is added afterwards.
        .route_layer(middleware::from_fn_with_state(state.clone(), reset_gate));
    let protected = gated
        .route(
            "/reset",
            get(reset_get)
                .post(reset_start)
                .layer(DefaultBodyLimit::max(RESET_BODY_LIMIT)),
        )
        // `route_layer`: unknown paths stay 404 instead of turning into 401.
        // Added last, so it runs before the reset gate.
        .route_layer(middleware::from_fn_with_state(state, require_bearer));
    Router::new().route("/health", get(health)).merge(protected)
}

/// Fixed message of the reset gate and of a second `POST /reset`
/// (`{"error":"conflict: reset in progress"}`).
const RESET_IN_PROGRESS: &str = "reset in progress";

/// Reset gate: while a reset runs, `POST`/`PUT`/`PATCH`/`DELETE` get 409
/// `{"error":"conflict: reset in progress"}`. Reads pass untouched.
/// Applied to every protected route except `/reset`. Background loops are
/// not affected (they read the emptied stores).
///
/// A mutating request holds a read guard of `reset_lock` until its response
/// is ready, and the reset task takes the write guard before it starts, so
/// change requests already running when a reset begins finish first (none
/// can write after a store was cleared). The guard is only tried, never
/// awaited: while the reset holds the lock or waits for it (tokio's RwLock
/// is fair, so a queued writer makes `try_read` fail), the request gets the
/// 409 at once. The HTTP timeout (30 s) bounds how long a request can hold
/// it.
async fn reset_gate(State(state): State<AppState>, req: Request, next: Next) -> Response {
    let mutating = matches!(
        *req.method(),
        Method::POST | Method::PUT | Method::PATCH | Method::DELETE
    );
    if !mutating {
        return next.run(req).await;
    }
    let in_progress = || {
        ApiError::from(rpi_netmgr_core::Error::Conflict(RESET_IN_PROGRESS.into())).into_response()
    };
    if state.reset_job.is_running() {
        return in_progress();
    }
    let Ok(_guard) = state.reset_lock.try_read() else {
        return in_progress();
    };
    next.run(req).await
}

// ---------------------------------------------------------------------------
// Reset
//
// `POST /reset` validates the request, switches the job to `running` and
// runs `ResetService::run` on a background task (stopping VPNs and hotspots
// can take longer than the HTTP timeout); `GET /reset` reports progress and
// keeps the last report until the next reset or a restart. Wi-Fi profiles
// that are active right now are kept, so the app doesn't cut off its own
// connection.
// ---------------------------------------------------------------------------

/// Body limit of `POST /reset` (six booleans).
const RESET_BODY_LIMIT: usize = 1024;

/// Generic hint for malformed `POST /reset` bodies.
const RESET_BODY_SHAPE: &str = "body must be JSON: {\"routes\": bool, \"hotspots\": bool, \"vpns\": bool, \"free\": bool, \"wifi\": bool, \"forwarding\": bool}";

/// `{"reset": ResetState}`.
#[derive(Debug, Serialize)]
struct ResetResponse {
    reset: ResetState,
}

/// `GET /reset`: 200 `{"reset"}`.
async fn reset_get(State(state): State<AppState>) -> Json<ResetResponse> {
    Json(ResetResponse {
        reset: state.reset_job.snapshot(),
    })
}

/// `POST /reset`: 202 `{"reset"}` (state `running`); 400 if the request is
/// invalid; 409 if a reset is already running.
async fn reset_start(
    State(state): State<AppState>,
    body: Result<Json<ResetRequest>, JsonRejection>,
) -> Result<Response, ApiError> {
    let Json(req) = match body {
        Ok(body) => body,
        Err(rejection) => return Ok(bad_body(&rejection, RESET_BODY_SHAPE)),
    };
    req.validate()?;
    let Some(started) = state.reset_job.try_start(req) else {
        return Err(rpi_netmgr_core::Error::Conflict(RESET_IN_PROGRESS.into()).into());
    };
    tracing::info!(request = ?req, "reset started");

    let job = Arc::clone(&state.reset_job);
    let service = Arc::clone(&state.reset);
    let progress_job = Arc::clone(&job);
    let lock = Arc::clone(&state.reset_lock);
    let run = tokio::spawn(async move {
        // Waits for change requests that passed the gate before the job
        // switched to `running`; new ones get 409 from now on. Dropped when
        // this task ends (or panics), so the gate always reopens.
        let _drained = lock.write().await;
        let progress = move |category: ResetCategory| {
            tracing::info!(%category, "reset step");
            progress_job.set_step(category);
        };
        service.run(&req, true, &progress).await
    });
    // A supervisor, so a panicking reset still ends in `done` and the gate
    // opens again.
    tokio::spawn(async move {
        let report = match run.await {
            Ok(report) => report,
            Err(e) => {
                tracing::error!(error = %e, "reset task failed");
                aborted_report(&req)
            }
        };
        tracing::info!(failed = report.any_failed(), "reset finished");
        job.finish(report);
    });

    Ok((StatusCode::ACCEPTED, Json(ResetResponse { reset: started })).into_response())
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
    // Hotspot interfaces carry the hotspot gateway, not a reachable address.
    let exclude = state.wifi.hotspot_ifaces();
    // Interface enumeration and the hostname file read are blocking I/O.
    let (hostname, info) = tokio::task::spawn_blocking(move || {
        let hostname = read_hostname()
            .map(|h| h.trim().to_owned())
            .filter(|h| !h.is_empty());
        (
            hostname,
            current_net_info(bind_addr, iface.as_deref(), &exclude),
        )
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

// ---------------------------------------------------------------------------
// Hotspot
//
// Over HTTP only. `PUT` bodies hold the hotspot password: they are never
// logged (`HotspotRequest`'s `Debug` redacts it) and serde's message is never
// echoed. Responses carry the password only in `Hotspot.password`, for the
// authenticated owner. Core's mutations do a few small `fsync`ed file writes
// inline (as documented on `HotspotService`).
// ---------------------------------------------------------------------------

/// Body limit of `PUT /hotspot/{iface}` (SSID ≤ 32 bytes, password ≤ 64
/// chars, band, hidden, JSON escaping).
const HOTSPOT_BODY_LIMIT: usize = 4 * 1024;

/// Generic hint for malformed hotspot request bodies (never serde's message).
const HOTSPOT_BODY_SHAPE: &str = "body must be JSON: {\"ssid\": string, \"password\": string, \"band\": \"2.4\" | \"5\", \"hidden\": bool}";

/// `{"hotspot": Hotspot}` (PUT, enable, disable).
#[derive(Debug, Serialize)]
struct HotspotResponse {
    hotspot: Hotspot,
}

/// `{"clients": [Client]}` (clients, block, unblock).
#[derive(Debug, Serialize)]
struct ClientsResponse {
    clients: Vec<Client>,
}

/// Parses the `{mac}` path segment; 400 with a fixed message otherwise.
fn mac_param(raw: &str) -> Result<MacAddr, ApiError> {
    Ok(MacAddr::from_str(raw)?)
}

/// `GET /hotspot`: every configured hotspot with its live state, plus
/// whether nftables is installed.
async fn hotspot_list(State(state): State<AppState>) -> Result<Json<HotspotList>, ApiError> {
    Ok(Json(state.hotspot.list().await?))
}

/// `PUT /hotspot/{iface}`: creates or replaces the settings. 200
/// `{"hotspot"}`. An enabled hotspot is re-applied and re-activated.
async fn hotspot_configure(
    State(state): State<AppState>,
    Path(iface): Path<String>,
    body: Result<Json<HotspotRequest>, JsonRejection>,
) -> Result<Response, ApiError> {
    let Json(body) = match body {
        Ok(body) => body,
        Err(rejection) => return Ok(bad_body(&rejection, HOTSPOT_BODY_SHAPE)),
    };
    let settings = body.into_settings()?;
    let hotspot = state.hotspot.configure(&iface, settings).await?;
    Ok(Json(HotspotResponse { hotspot }).into_response())
}

/// `POST /hotspot/{iface}/enable`: firewall first, then starts the access
/// point. 202 `{"hotspot"}` (usually `starting`). Takes no body.
async fn hotspot_enable(
    State(state): State<AppState>,
    Path(iface): Path<String>,
) -> Result<Response, ApiError> {
    let hotspot = state.hotspot.enable(&iface).await?;
    Ok((StatusCode::ACCEPTED, Json(HotspotResponse { hotspot })).into_response())
}

/// `POST /hotspot/{iface}/disable`: stops the access point, then relaxes
/// the firewall. 200 `{"hotspot"}`. Idempotent. Takes no body.
async fn hotspot_disable(
    State(state): State<AppState>,
    Path(iface): Path<String>,
) -> Result<Json<HotspotResponse>, ApiError> {
    let hotspot = state.hotspot.disable(&iface).await?;
    Ok(Json(HotspotResponse { hotspot }))
}

/// `DELETE /hotspot/{iface}`: disables, then deletes the profile and the
/// config. 204.
async fn hotspot_delete(
    State(state): State<AppState>,
    Path(iface): Path<String>,
) -> Result<StatusCode, ApiError> {
    state.hotspot.delete(&iface).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `GET /hotspot/{iface}/clients`: `{"clients"}`.
async fn hotspot_clients(
    State(state): State<AppState>,
    Path(iface): Path<String>,
) -> Result<Json<ClientsResponse>, ApiError> {
    let clients = state.hotspot.clients(&iface).await?;
    Ok(Json(ClientsResponse { clients }))
}

/// `POST /hotspot/{iface}/clients/{mac}/block`: `{"clients"}`. Takes no
/// body.
async fn hotspot_block(
    State(state): State<AppState>,
    Path((iface, mac)): Path<(String, String)>,
) -> Result<Json<ClientsResponse>, ApiError> {
    let mac = mac_param(&mac)?;
    let clients = state.hotspot.block(&iface, mac).await?;
    Ok(Json(ClientsResponse { clients }))
}

/// `POST /hotspot/{iface}/clients/{mac}/unblock`: `{"clients"}`. Takes no
/// body.
async fn hotspot_unblock(
    State(state): State<AppState>,
    Path((iface, mac)): Path<(String, String)>,
) -> Result<Json<ClientsResponse>, ApiError> {
    let mac = mac_param(&mac)?;
    let clients = state.hotspot.unblock(&iface, mac).await?;
    Ok(Json(ClientsResponse { clients }))
}

// ---------------------------------------------------------------------------
// Policy routes
//
// Over HTTP only. Core validates every request (`RouteRequest::validate`)
// and renders the system files only from parsed values. Mutations reconcile
// immediately; a failed reconcile still answers 2xx with the route's status
// `error` (core swallows it). Core's mutations write `routes.json` (and on
// reconcile `routes.ip`/`routes.nft`) inline with `fsync`, like VPN/hotspot.
// ---------------------------------------------------------------------------

/// Body limit of the routes endpoints (≤ 8 sources + 8 destinations, a
/// name of ≤ 64 chars, or ≤ 32 ids; generous for JSON whitespace).
const ROUTES_BODY_LIMIT: usize = 16 * 1024;

/// Generic hint for malformed route bodies (never serde's message).
const ROUTE_BODY_SHAPE: &str = "body must be a JSON object with the documented route fields";

/// Generic hint for malformed `PUT /routes/order` bodies.
const ROUTE_ORDER_SHAPE: &str = "body must be JSON: {\"ids\": [number, ...]}";

/// `{"route": Route}` (POST, PUT, enable, disable).
#[derive(Debug, Serialize)]
struct RouteResponse {
    route: Route,
}

/// `{"routes": [Route]}` (`PUT /routes/order`).
#[derive(Debug, Serialize)]
struct RoutesResponse {
    routes: Vec<Route>,
}

/// Parses the `{id}` path segment: 1–[`routing::MAX_ROUTES`], else 404
/// with a generic message (the segment is never echoed).
fn route_id(raw: &str) -> Result<u8, ApiError> {
    raw.parse::<u8>()
        .ok()
        .filter(|id| (1..=routing::MAX_ROUTES).contains(id))
        .ok_or_else(|| rpi_netmgr_core::Error::NotFound("route".into()).into())
}

/// `GET /routes`: every route in list order with its status, plus whether
/// `ip`, `nft` and `sysctl` are installed.
async fn routes_list(State(state): State<AppState>) -> Result<Json<RouteList>, ApiError> {
    Ok(Json(state.routes.list().await?))
}

/// `POST /routes`: appends a route. 201 `{"route"}`.
async fn routes_create(
    State(state): State<AppState>,
    body: Result<Json<RouteRequest>, JsonRejection>,
) -> Result<Response, ApiError> {
    let Json(body) = match body {
        Ok(body) => body,
        Err(rejection) => return Ok(bad_body(&rejection, ROUTE_BODY_SHAPE)),
    };
    let route = state.routes.create(body).await?;
    Ok((StatusCode::CREATED, Json(RouteResponse { route })).into_response())
}

/// `PUT /routes/{id}`: replaces a route, keeping its position. 200
/// `{"route"}`.
async fn routes_update(
    State(state): State<AppState>,
    Path(id): Path<String>,
    body: Result<Json<RouteRequest>, JsonRejection>,
) -> Result<Response, ApiError> {
    let id = route_id(&id)?;
    let Json(body) = match body {
        Ok(body) => body,
        Err(rejection) => return Ok(bad_body(&rejection, ROUTE_BODY_SHAPE)),
    };
    let route = state.routes.update(id, body).await?;
    Ok(Json(RouteResponse { route }).into_response())
}

/// `DELETE /routes/{id}`: removes a route. 204.
async fn routes_delete(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<StatusCode, ApiError> {
    let id = route_id(&id)?;
    state.routes.delete(id).await?;
    Ok(StatusCode::NO_CONTENT)
}

/// `POST /routes/{id}/enable`: 200 `{"route"}`. Takes no body.
async fn routes_enable(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<Json<RouteResponse>, ApiError> {
    let id = route_id(&id)?;
    let route = state.routes.set_enabled(id, true).await?;
    Ok(Json(RouteResponse { route }))
}

/// `POST /routes/{id}/disable`: 200 `{"route"}`. Takes no body.
async fn routes_disable(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Result<Json<RouteResponse>, ApiError> {
    let id = route_id(&id)?;
    let route = state.routes.set_enabled(id, false).await?;
    Ok(Json(RouteResponse { route }))
}

/// `PUT /routes/order`: `{"ids":[…]}` must be a permutation of all ids.
/// 200 `{"routes"}` in the new order.
async fn routes_reorder(
    State(state): State<AppState>,
    body: Result<Json<ReorderRequest>, JsonRejection>,
) -> Result<Response, ApiError> {
    let Json(body) = match body {
        Ok(body) => body,
        Err(rejection) => return Ok(bad_body(&rejection, ROUTE_ORDER_SHAPE)),
    };
    let routes = state.routes.reorder(&body.ids).await?;
    Ok(Json(RoutesResponse { routes }).into_response())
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
