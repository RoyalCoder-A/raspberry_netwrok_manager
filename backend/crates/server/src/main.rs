mod auth;
mod ble;
mod config;
mod error;
mod net;
mod routes;
mod state;

use std::{io::Write, sync::Arc, time::Duration};

use anyhow::Context;
use rpi_netmgr_core::{
    free::FreeStore,
    hotspot::{HotspotService, HotspotStore},
    reset::{ResetCategory, ResetRequest, ResetService},
    routing::{RouteService, RouteStore},
    token::ApiToken,
    vpn::{VpnService, VpnStore},
    wifi::WifiService,
};
use serde_json::json;
use tokio::{net::TcpListener, signal, sync::watch, task::JoinHandle, time::MissedTickBehavior};
use tracing_subscriber::{EnvFilter, layer::SubscriberExt, util::SubscriberInitExt};

use crate::{
    config::Config,
    state::{AppState, ResetJob},
};

/// How long to wait for background tasks to stop after the HTTP server.
const TASK_SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(3);
/// How often freed interfaces, hotspots and VPN desired states are
/// re-applied.
const RECONCILE_INTERVAL: Duration = Duration::from_secs(30);
/// Upper bound for the reconcile before the server starts listening.
const STARTUP_RECONCILE_TIMEOUT: Duration = Duration::from_secs(15);
/// How often policy routes are re-rendered against the live state (a tunnel
/// that came up is used within about this long).
const ROUTES_INTERVAL: Duration = Duration::from_secs(5);
/// Every this many [`ROUTES_INTERVAL`] ticks the route loop forces a reload
/// (6 × 5 s = 30 s), which repairs an external flush.
const ROUTES_FORCE_EVERY: u32 = 6;
/// Upper bound for one route reconcile in the loop (snapshot plus up to
/// three oneshot loads of `net::routing::ROUTES_JOB_TIMEOUT` each).
const ROUTES_RECONCILE_TIMEOUT: Duration = Duration::from_secs(30);

/// Upper bound for `rpi-netmgr-server reset --all` (the uninstall helper
/// kills it after 180 s).
const CLI_RESET_TIMEOUT: Duration = Duration::from_secs(170);

const USAGE: &str = "usage: rpi-netmgr-server [reset --all]";

/// What the command line asks for.
enum Mode {
    /// No arguments: run the HTTP server.
    Serve,
    /// `reset --all`: reset everything and exit.
    ResetAll,
}

fn main() -> std::process::ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mode = match args
        .iter()
        .map(String::as_str)
        .collect::<Vec<_>>()
        .as_slice()
    {
        [] => Mode::Serve,
        ["reset", "--all"] => Mode::ResetAll,
        _ => {
            eprintln!("{USAGE}");
            return std::process::ExitCode::from(2);
        }
    };
    let runtime = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("rpi-netmgr-server: could not start the async runtime: {e}");
            return std::process::ExitCode::FAILURE;
        }
    };
    match mode {
        Mode::Serve => match runtime.block_on(serve()) {
            Ok(()) => std::process::ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("Error: {e:?}");
                std::process::ExitCode::FAILURE
            }
        },
        Mode::ResetAll => {
            let code = runtime.block_on(reset_cli());
            // Don't wait for a stuck blocking task after a timeout.
            runtime.shutdown_timeout(TASK_SHUTDOWN_TIMEOUT);
            code
        }
    }
}

/// The services shared by the HTTP server and the reset CLI.
struct Services {
    wifi: Arc<WifiService>,
    vpn: Arc<VpnService>,
    hotspot: Arc<HotspotService>,
    routes: Arc<RouteService>,
    reset: Arc<ResetService>,
}

/// Loads the stores from the configured paths and builds the services on
/// this platform's backends. Starts nothing.
async fn build_services(config: &Config) -> anyhow::Result<Services> {
    let free_store = load_free_store(config).await?;
    let wifi = Arc::new(WifiService::new(net::backend()).with_free_store(free_store));
    let vpn_store = load_vpn_store(config).await?;
    let vpn = Arc::new(VpnService::new(net::vpn_backend(), vpn_store));
    let hotspot_store = load_hotspot_store(config).await?;
    let hotspot = Arc::new(HotspotService::new(
        net::hotspot_backend(),
        hotspot_store,
        Arc::clone(&wifi),
    ));
    let routes_store = load_routes_store(config).await?;
    let routes = Arc::new(RouteService::new(
        net::routing_backend(),
        routes_store,
        Arc::clone(&hotspot),
        Arc::clone(&vpn),
    ));
    let reset = Arc::new(ResetService::new(
        Arc::clone(&routes),
        Arc::clone(&hotspot),
        Arc::clone(&vpn),
        Arc::clone(&wifi),
    ));
    Ok(Services {
        wifi,
        vpn,
        hotspot,
        routes,
        reset,
    })
}

/// Writes one line to stdout, ignoring errors (the uninstall helper's SSH
/// session may be gone; the reset must go on).
fn print_line(line: &str) {
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "{line}");
    let _ = out.flush();
}

/// `rpi-netmgr-server reset --all`: the full reset of the uninstall, without
/// HTTP, BLE or the reconcile loops (the service is stopped by then).
/// Wi-Fi profiles in use are kept (`keep_active`), so a headless Pi stays
/// reachable. Logs go to stderr; stdout gets one JSON line per step start
/// (`{"step":"<category>"}`) and one per category result
/// (`{"category","status","detail","removed"}`), then
/// `{"done":true,"failed":bool}`. Exit code: 0 if no category `failed`, 1
/// otherwise (also on a config error or the [`CLI_RESET_TIMEOUT`]).
async fn reset_cli() -> std::process::ExitCode {
    tracing_subscriber::registry()
        .with(
            EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "rpi_netmgr_server=info,rpi_netmgr_core=info".into()),
        )
        .with(tracing_subscriber::fmt::layer().with_writer(std::io::stderr))
        .init();

    let run = async {
        // Same env as the service, but BLE is never used here, so its
        // settings (e.g. a missing BLE_PIN) can't stop the reset.
        let config =
            Config::from_lookup(|key| std::env::var(key).ok(), config::read_hostname, false)?;
        let services = build_services(&config).await?;
        let progress = |category: ResetCategory| {
            print_line(&json!({ "step": category }).to_string());
        };
        Ok::<_, anyhow::Error>(
            services
                .reset
                .run(&ResetRequest::all(), true, &progress)
                .await,
        )
    };
    let report = match tokio::time::timeout(CLI_RESET_TIMEOUT, run).await {
        Ok(Ok(report)) => report,
        Ok(Err(e)) => {
            eprintln!("rpi-netmgr-server: reset failed: {e:#}");
            print_line(
                &json!({ "done": true, "failed": true, "error": "setup failed" }).to_string(),
            );
            return std::process::ExitCode::FAILURE;
        }
        Err(_) => {
            eprintln!(
                "rpi-netmgr-server: reset timed out after {}s",
                CLI_RESET_TIMEOUT.as_secs()
            );
            print_line(&json!({ "done": true, "failed": true, "error": "timed out" }).to_string());
            return std::process::ExitCode::FAILURE;
        }
    };
    for category in &report.categories {
        match serde_json::to_string(category) {
            Ok(line) => print_line(&line),
            Err(e) => eprintln!("rpi-netmgr-server: could not encode a result: {e}"),
        }
    }
    let failed = report.any_failed();
    print_line(&json!({ "done": true, "failed": failed }).to_string());
    if failed {
        std::process::ExitCode::FAILURE
    } else {
        std::process::ExitCode::SUCCESS
    }
}

async fn serve() -> anyhow::Result<()> {
    tracing_subscriber::registry()
        .with(
            EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "rpi_netmgr_server=debug,tower_http=info".into()),
        )
        .with(tracing_subscriber::fmt::layer())
        .init();

    let config = Config::from_env()?;
    let token = Arc::new(load_token(&config).await?);
    let Services {
        wifi,
        vpn,
        hotspot,
        routes,
        reset,
    } = build_services(&config).await?;

    // Re-apply freed interfaces (autoconnect is runtime-only in
    // NetworkManager, so it was reset by a reboot), then the enabled
    // hotspots (firewall first, then the access points), and bring up the
    // VPN tunnels marked autoconnect, once before serving. The VPN runs
    // concurrently with the other two; everything is bounded by the same
    // timeout.
    tokio::join!(
        reconcile_free_and_hotspot(&wifi, &hotspot, STARTUP_RECONCILE_TIMEOUT),
        reconcile_vpn(&vpn, STARTUP_RECONCILE_TIMEOUT),
    );
    // Then the policy routes, which read the hotspot subnets and the VPN
    // configs (forced, so rules lost in a reboot or flush are loaded again).
    let routes_err = try_reconcile_routes(&routes, true, STARTUP_RECONCILE_TIMEOUT).await;
    if let Some(e) = &routes_err {
        tracing::warn!(error = %e, "applying routes failed");
    }

    let (stop_tx, stop_rx) = watch::channel(false);
    let reconcile_task = spawn_reconciler(
        Arc::clone(&wifi),
        Arc::clone(&hotspot),
        Arc::clone(&vpn),
        stop_rx.clone(),
    );
    let routes_task = spawn_route_loop(Arc::clone(&routes), routes_err, stop_rx.clone());
    let ble_task = spawn_ble(&config, Arc::clone(&wifi), Arc::clone(&token), stop_rx);

    let state = AppState {
        wifi,
        vpn,
        hotspot,
        routes,
        reset,
        reset_job: Arc::new(ResetJob::default()),
        reset_lock: Arc::new(tokio::sync::RwLock::new(())),
        token,
        bind_addr: config.bind_addr,
        ble_iface: config.ble.as_ref().and_then(|b| b.iface.clone()),
    };
    let app = routes::app(state);
    let listener = TcpListener::bind(config.bind_addr).await?;
    tracing::info!("listening on {}", listener.local_addr()?);

    let served = axum::serve(listener, app)
        .with_graceful_shutdown(shutdown_signal())
        .await;

    // Stop background tasks whether the server shut down cleanly or failed.
    let _ = stop_tx.send(true);
    if let Some(task) = ble_task
        && tokio::time::timeout(TASK_SHUTDOWN_TIMEOUT, task)
            .await
            .is_err()
    {
        tracing::warn!("BLE service did not stop in time");
    }
    if tokio::time::timeout(TASK_SHUTDOWN_TIMEOUT, reconcile_task)
        .await
        .is_err()
    {
        tracing::warn!("reconciler did not stop in time");
    }
    if tokio::time::timeout(TASK_SHUTDOWN_TIMEOUT, routes_task)
        .await
        .is_err()
    {
        tracing::warn!("route loop did not stop in time");
    }

    served?;
    Ok(())
}

/// Loads the API token from `API_TOKEN_FILE`, creating it on first start.
/// The token itself is never logged.
async fn load_token(config: &Config) -> anyhow::Result<ApiToken> {
    let path = config.api_token_file.clone();
    let shown = path.display().to_string();
    let token = tokio::task::spawn_blocking(move || ApiToken::load_or_create(&path))
        .await
        .context("API token task failed")?
        .with_context(|| format!("loading or creating the API token file {shown}"))?;
    tracing::info!("API token loaded from {shown}");
    Ok(token)
}

/// Loads the set of freed interfaces from `FREE_IFACES_FILE`. A missing file
/// is an empty set; an unreadable or corrupt one is logged and treated as
/// empty, so this only fails if the blocking task itself fails.
async fn load_free_store(config: &Config) -> anyhow::Result<FreeStore> {
    let path = config.free_ifaces_file.clone();
    let (store, warning) = tokio::task::spawn_blocking(move || FreeStore::load(path))
        .await
        .context("free interfaces task failed")?;
    if let Some(warning) = warning {
        tracing::warn!("free interfaces file: {warning}");
    }
    tracing::info!(
        free = ?store.names(),
        "free interfaces loaded from {}",
        store.path().display()
    );
    Ok(store)
}

/// Loads the stored VPN configs from `VPN_DIR`. A missing index is an empty
/// store; an unreadable or corrupt one is logged and treated as empty, so
/// this only fails if the blocking task itself fails.
async fn load_vpn_store(config: &Config) -> anyhow::Result<VpnStore> {
    let dir = config.vpn_dir.clone();
    let (store, warning) = tokio::task::spawn_blocking(move || VpnStore::load(dir))
        .await
        .context("VPN store task failed")?;
    if let Some(warning) = warning {
        tracing::warn!("VPN configs: {warning}");
    }
    tracing::info!(
        configs = store.len(),
        "VPN configs loaded from {}",
        store.dir().display()
    );
    Ok(store)
}

/// Loads the stored hotspot configs from `HOTSPOT_DIR`. A missing file is
/// an empty store; an unreadable or corrupt one is logged and treated as
/// empty, so this only fails if the blocking task itself fails.
async fn load_hotspot_store(config: &Config) -> anyhow::Result<HotspotStore> {
    let dir = config.hotspot_dir.clone();
    let (store, warning) = tokio::task::spawn_blocking(move || HotspotStore::load(dir))
        .await
        .context("hotspot store task failed")?;
    if let Some(warning) = warning {
        tracing::warn!("hotspot configs: {warning}");
    }
    tracing::info!(
        enabled = ?store.enabled_ifaces(),
        "hotspot configs loaded from {}",
        store.dir().display()
    );
    Ok(store)
}

/// Loads the stored policy routes from `ROUTES_DIR`. A missing file is an
/// empty store; an unreadable or corrupt one is logged and treated as empty,
/// so this only fails if the blocking task itself fails.
async fn load_routes_store(config: &Config) -> anyhow::Result<RouteStore> {
    let dir = config.routes_dir.clone();
    let (store, warning) = tokio::task::spawn_blocking(move || RouteStore::load(dir))
        .await
        .context("routes store task failed")?;
    if let Some(warning) = warning {
        tracing::warn!("routes: {warning}");
    }
    tracing::info!(
        routes = store.len(),
        "routes loaded from {}",
        store.dir().display()
    );
    Ok(store)
}

/// Runs one [`RouteService::reconcile`], bounded by `limit`. Returns the
/// failure as text (`None` on success); the per-route status already carries
/// it. On timeout the reconcile is dropped; whatever didn't finish loading
/// is reloaded on the next call.
async fn try_reconcile_routes(
    routes: &RouteService,
    force: bool,
    limit: Duration,
) -> Option<String> {
    match tokio::time::timeout(limit, routes.reconcile(force)).await {
        Ok(Ok(())) => None,
        Ok(Err(e)) => Some(e.to_string()),
        Err(_) => Some("timed out".into()),
    }
}

/// Every [`ROUTES_INTERVAL`], re-renders the policy routes against the live
/// state and loads what changed (a tunnel that came up, a gateway change);
/// every [`ROUTES_FORCE_EVERY`]th tick the load is forced (only while a
/// route is enabled), so an external `nft flush ruleset` or `ip rule flush`
/// is repaired. A failure is logged only when its text differs from the last
/// one logged (a load that keeps failing returns the same error every tick),
/// and recovery is logged once. `last_err` is the startup reconcile's failure
/// (already logged). Stops when `stop` turns `true` or its sender is
/// dropped.
fn spawn_route_loop(
    routes: Arc<RouteService>,
    mut last_err: Option<String>,
    mut stop: watch::Receiver<bool>,
) -> JoinHandle<()> {
    tokio::spawn(async move {
        let mut ticks = tokio::time::interval_at(
            tokio::time::Instant::now() + ROUTES_INTERVAL,
            ROUTES_INTERVAL,
        );
        ticks.set_missed_tick_behavior(MissedTickBehavior::Delay);
        let mut tick: u32 = 0;
        loop {
            if *stop.borrow() {
                break;
            }
            tokio::select! {
                _ = ticks.tick() => {}
                changed = stop.changed() => {
                    if changed.is_err() {
                        break;
                    }
                    continue;
                }
            }
            tick = (tick + 1) % ROUTES_FORCE_EVERY;
            let force = tick == 0;
            let outcome = tokio::select! {
                outcome = try_reconcile_routes(&routes, force, ROUTES_RECONCILE_TIMEOUT) => outcome,
                _ = stop.wait_for(|stopped| *stopped) => break,
            };
            match outcome {
                Some(e) if last_err.as_deref() != Some(e.as_str()) => {
                    tracing::warn!(error = %e, "applying routes failed");
                    last_err = Some(e);
                }
                Some(_) => {}
                None => {
                    if last_err.take().is_some() {
                        tracing::info!("applying routes works again");
                    }
                }
            }
        }
        tracing::debug!("route loop stopped");
    })
}

/// Runs [`reconcile_free`], then [`reconcile_hotspot`] (it relies on the
/// free set being applied), both within one overall `limit`.
async fn reconcile_free_and_hotspot(wifi: &WifiService, hotspot: &HotspotService, limit: Duration) {
    let deadline = tokio::time::Instant::now() + limit;
    reconcile_free(wifi, limit).await;
    let left = deadline.saturating_duration_since(tokio::time::Instant::now());
    reconcile_hotspot(hotspot, left).await;
}

/// Runs one [`HotspotService::reconcile`], bounded by `limit`. Failures
/// (e.g. the firewall couldn't be loaded, an interface is absent or not
/// free) are only logged.
async fn reconcile_hotspot(hotspot: &HotspotService, limit: Duration) {
    match tokio::time::timeout(limit, hotspot.reconcile()).await {
        Ok(Ok(())) => {}
        Ok(Err(e)) => tracing::warn!(error = %e, "re-applying hotspots failed"),
        Err(_) => tracing::warn!("re-applying hotspots timed out"),
    }
}

/// Runs one [`WifiService::reconcile_free`], bounded by `limit`. Failures
/// are only logged.
async fn reconcile_free(wifi: &WifiService, limit: Duration) {
    match tokio::time::timeout(limit, wifi.reconcile_free()).await {
        Ok(Ok(())) => {}
        Ok(Err(e)) => tracing::warn!(error = %e, "re-applying free interfaces failed"),
        Err(_) => tracing::warn!("re-applying free interfaces timed out"),
    }
}

/// Runs one [`VpnService::reconcile`], bounded by `limit`. Failures are only
/// logged. On timeout the reconcile is dropped (its per-config busy marks
/// are released) and the next round picks up the rest.
async fn reconcile_vpn(vpn: &VpnService, limit: Duration) {
    match tokio::time::timeout(limit, vpn.reconcile()).await {
        Ok(Ok(())) => {}
        Ok(Err(e)) => tracing::warn!(error = %e, "re-applying VPN states failed"),
        Err(_) => tracing::warn!("re-applying VPN states timed out"),
    }
}

/// Every [`RECONCILE_INTERVAL`], re-applies the freed interfaces (covers a
/// replugged dongle, a NetworkManager restart or autoconnect being turned
/// back on elsewhere), then the enabled hotspots (re-loads the firewall, so
/// an nftables flush is repaired, and restarts access points that went
/// down), and concurrently the VPN desired states (restarts tunnels that
/// exited cleanly, stops stray ones), until `stop` turns `true` or its
/// sender is dropped.
fn spawn_reconciler(
    wifi: Arc<WifiService>,
    hotspot: Arc<HotspotService>,
    vpn: Arc<VpnService>,
    mut stop: watch::Receiver<bool>,
) -> JoinHandle<()> {
    tokio::spawn(async move {
        let mut ticks = tokio::time::interval_at(
            tokio::time::Instant::now() + RECONCILE_INTERVAL,
            RECONCILE_INTERVAL,
        );
        ticks.set_missed_tick_behavior(MissedTickBehavior::Delay);
        loop {
            if *stop.borrow() {
                break;
            }
            tokio::select! {
                _ = ticks.tick() => {}
                changed = stop.changed() => {
                    if changed.is_err() {
                        break;
                    }
                    continue;
                }
            }
            tokio::select! {
                _ = async {
                    tokio::join!(
                        reconcile_free_and_hotspot(&wifi, &hotspot, RECONCILE_INTERVAL),
                        reconcile_vpn(&vpn, RECONCILE_INTERVAL),
                    )
                } => {}
                _ = stop.wait_for(|stopped| *stopped) => break,
            }
        }
        tracing::debug!("reconciler stopped");
    })
}

/// Starts the BLE task (IP discovery and BLE Wi-Fi management) if it is
/// enabled and supported.
fn spawn_ble(
    config: &Config,
    wifi: Arc<WifiService>,
    token: Arc<ApiToken>,
    stop: watch::Receiver<bool>,
) -> Option<JoinHandle<()>> {
    if config.ble_unsupported {
        tracing::warn!("BLE_ENABLED is set, but BLE is only supported on Linux; skipping BLE");
    }
    let Some(ble_config) = config.ble.clone() else {
        tracing::info!("BLE IP discovery disabled");
        return None;
    };

    #[cfg(target_os = "linux")]
    {
        let services = ble::BleServices { wifi, token };
        Some(tokio::spawn(ble::run(
            ble_config,
            config.bind_addr,
            services,
            stop,
        )))
    }
    #[cfg(not(target_os = "linux"))]
    {
        // `Config` never enables BLE on unsupported platforms.
        let _ = (ble_config, wifi, token, stop);
        None
    }
}

async fn shutdown_signal() {
    let ctrl_c = async {
        signal::ctrl_c()
            .await
            .expect("failed to install Ctrl+C handler");
    };

    #[cfg(unix)]
    let terminate = async {
        signal::unix::signal(signal::unix::SignalKind::terminate())
            .expect("failed to install SIGTERM handler")
            .recv()
            .await;
    };

    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        _ = ctrl_c => {},
        _ = terminate => {},
    }
    tracing::info!("shutting down");
}
