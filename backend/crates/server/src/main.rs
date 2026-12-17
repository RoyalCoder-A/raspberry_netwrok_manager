mod auth;
mod ble;
mod config;
mod error;
mod net;
mod routes;
mod state;

use std::{sync::Arc, time::Duration};

use anyhow::Context;
use rpi_netmgr_core::{
    free::FreeStore,
    token::ApiToken,
    vpn::{VpnService, VpnStore},
    wifi::WifiService,
};
use tokio::{net::TcpListener, signal, sync::watch, task::JoinHandle, time::MissedTickBehavior};
use tracing_subscriber::{EnvFilter, layer::SubscriberExt, util::SubscriberInitExt};

use crate::{config::Config, state::AppState};

/// How long to wait for background tasks to stop after the HTTP server.
const TASK_SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(3);
/// How often freed interfaces and VPN desired states are re-applied.
const RECONCILE_INTERVAL: Duration = Duration::from_secs(30);
/// Upper bound for the reconcile before the server starts listening.
const STARTUP_RECONCILE_TIMEOUT: Duration = Duration::from_secs(15);

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    tracing_subscriber::registry()
        .with(
            EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "rpi_netmgr_server=debug,tower_http=info".into()),
        )
        .with(tracing_subscriber::fmt::layer())
        .init();

    let config = Config::from_env()?;
    let token = Arc::new(load_token(&config).await?);
    let free_store = load_free_store(&config).await?;
    let wifi = Arc::new(WifiService::new(net::backend()).with_free_store(free_store));
    let vpn_store = load_vpn_store(&config).await?;
    let vpn = Arc::new(VpnService::new(net::vpn_backend(), vpn_store));

    // Re-apply freed interfaces (autoconnect is runtime-only in
    // NetworkManager, so it was reset by a reboot) and bring up the VPN
    // tunnels marked autoconnect, once before serving. Both run concurrently
    // and are bounded by the same timeout.
    tokio::join!(
        reconcile_free(&wifi, STARTUP_RECONCILE_TIMEOUT),
        reconcile_vpn(&vpn, STARTUP_RECONCILE_TIMEOUT),
    );

    let (stop_tx, stop_rx) = watch::channel(false);
    let reconcile_task = spawn_reconciler(Arc::clone(&wifi), Arc::clone(&vpn), stop_rx.clone());
    let ble_task = spawn_ble(&config, Arc::clone(&wifi), Arc::clone(&token), stop_rx);

    let state = AppState {
        wifi,
        vpn,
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
/// back on elsewhere) and the VPN desired states (restarts tunnels that
/// exited cleanly, stops stray ones), until `stop` turns `true` or its
/// sender is dropped.
fn spawn_reconciler(
    wifi: Arc<WifiService>,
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
                        reconcile_free(&wifi, RECONCILE_INTERVAL),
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
