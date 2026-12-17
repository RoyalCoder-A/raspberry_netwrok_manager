mod auth;
mod ble;
mod config;
mod error;
mod net;
mod routes;
mod state;

use std::{sync::Arc, time::Duration};

use anyhow::Context;
use rpi_netmgr_core::{token::ApiToken, wifi::WifiService};
use tokio::{net::TcpListener, signal, sync::watch, task::JoinHandle};
use tracing_subscriber::{EnvFilter, layer::SubscriberExt, util::SubscriberInitExt};

use crate::{config::Config, state::AppState};

/// How long to wait for background tasks to stop after the HTTP server.
const TASK_SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(3);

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
    let wifi = Arc::new(WifiService::new(net::backend()));

    let (stop_tx, stop_rx) = watch::channel(false);
    let ble_task = spawn_ble(&config, Arc::clone(&wifi), Arc::clone(&token), stop_rx);

    let state = AppState {
        wifi,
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
