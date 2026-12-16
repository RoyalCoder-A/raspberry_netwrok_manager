mod ble;
mod config;
mod error;
mod routes;
mod state;

use std::time::Duration;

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
    let (stop_tx, stop_rx) = watch::channel(false);
    let ble_task = spawn_ble(&config, stop_rx);

    let app = routes::app(AppState::default());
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

/// Starts the BLE IP discovery task if it is enabled and supported.
fn spawn_ble(config: &Config, stop: watch::Receiver<bool>) -> Option<JoinHandle<()>> {
    if config.ble_unsupported {
        tracing::warn!("BLE_ENABLED is set, but BLE is only supported on Linux; skipping BLE");
    }
    let Some(ble_config) = config.ble.clone() else {
        tracing::info!("BLE IP discovery disabled");
        return None;
    };

    #[cfg(target_os = "linux")]
    {
        Some(tokio::spawn(ble::run(ble_config, config.bind_addr, stop)))
    }
    #[cfg(not(target_os = "linux"))]
    {
        // `Config` never enables BLE on unsupported platforms.
        let _ = (ble_config, stop);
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
