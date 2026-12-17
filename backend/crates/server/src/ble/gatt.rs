//! BlueZ GATT server: advertisement, Auth/Info/Changed/Token/WifiCommand/
//! WifiResult characteristics, network-info polling and disconnect handling.

use std::{
    convert::Infallible,
    net::SocketAddr,
    pin::pin,
    sync::{Arc, Mutex, MutexGuard, PoisonError, RwLock},
    time::Instant,
};

use anyhow::{Context as _, bail};
use bluer::{
    Adapter, AdapterEvent, Address, DeviceEvent, DeviceProperty, Session, Uuid,
    adv::Advertisement,
    gatt::local::{
        Application, Characteristic, CharacteristicNotifier, CharacteristicNotify,
        CharacteristicNotifyMethod, CharacteristicRead, CharacteristicReadRequest,
        CharacteristicWrite, CharacteristicWriteMethod, CharacteristicWriteRequest, ReqError,
        ReqResult, Service,
    },
};
use futures::{FutureExt, StreamExt};
use rpi_netmgr_core::{
    discovery::{NetInfo, current_net_info},
    pin::AuthError,
};
use tokio::{
    sync::watch,
    time::{MissedTickBehavior, interval, sleep},
};

use super::{
    ADV_MAX_INTERVAL, ADV_MIN_INTERVAL, AUTH_UUID, AuthState, BleServices, CHANGED_UUID,
    ChangeTracker, CommandAccessError, INFO_UUID, POLL_INTERVAL, RETRY_DELAY, SERVICE_UUID,
    TOKEN_UUID, WIFI_COMMAND_UUID, WIFI_RESULT_UUID, agent, device_key, encode_counter,
    slice_at_offset,
    wifi_cmd::{WriteAction, execute},
};
use crate::config::BleConfig;

/// State shared by all characteristic callbacks. It outlives a single BlueZ
/// session, so PIN lockouts survive a `bluetoothd` restart.
struct Ctx {
    /// PIN guard, disconnect-watcher claims and Wi-Fi command state, behind
    /// one lock.
    auth: Mutex<AuthState>,
    /// Current `NetInfo` JSON served by the Info characteristic.
    info_json: RwLock<Vec<u8>>,
    services: BleServices,
    device_name: String,
    iface: Option<String>,
    bind_addr: SocketAddr,
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Runs the BLE service until `stop` becomes `true` (or its sender is
/// dropped). Any BlueZ failure is logged and retried after [`RETRY_DELAY`];
/// this function never returns an error, so it cannot take the HTTP server
/// down.
pub async fn run(
    config: BleConfig,
    bind_addr: SocketAddr,
    services: BleServices,
    mut stop: watch::Receiver<bool>,
) {
    let ctx = Arc::new(Ctx {
        auth: Mutex::new(AuthState::new(config.pin.guard())),
        info_json: RwLock::new(Vec::new()),
        services,
        device_name: config.device_name,
        iface: config.iface,
        bind_addr,
    });

    loop {
        tokio::select! {
            res = run_once(&ctx) => {
                let err = match res {
                    Err(err) => err,
                    Ok(never) => match never {},
                };
                tracing::error!(
                    "BLE service failed: {err:#}; retrying in {} s",
                    RETRY_DELAY.as_secs()
                );
            }
            _ = stop.wait_for(|stopped| *stopped) => break,
        }
        tokio::select! {
            () = sleep(RETRY_DELAY) => {}
            _ = stop.wait_for(|stopped| *stopped) => break,
        }
    }
    tracing::info!("BLE service stopped");
}

/// One BlueZ session: set up everything, then poll until something fails.
/// Dropping the future unregisters the agent, application and advertisement
/// and ends all spawned helper tasks.
async fn run_once(ctx: &Arc<Ctx>) -> anyhow::Result<Infallible> {
    let session = Session::new()
        .await
        .context("connecting to bluetoothd over D-Bus")?;
    let adapter = session
        .default_adapter()
        .await
        .context("getting default Bluetooth adapter")?;
    adapter
        .set_powered(true)
        .await
        .context("powering on Bluetooth adapter")?;
    adapter
        .set_pairable(true)
        .await
        .context("making Bluetooth adapter pairable")?;
    let _agent = agent::register(&session)
        .await
        .context("registering pairing agent")?;

    let mut tracker = ChangeTracker::new(compute_info(ctx).await?);
    *ctx.info_json
        .write()
        .unwrap_or_else(PoisonError::into_inner) = tracker.current().to_json_bytes();

    let (counter_tx, _) = watch::channel(tracker.counter());
    // Never sent on; dropping it (when this future ends) stops helper tasks.
    let (_alive_tx, alive_rx) = watch::channel(());

    let _app = adapter
        .serve_gatt_application(application(ctx, &adapter, &counter_tx, &alive_rx))
        .await
        .context("registering GATT application")?;
    let _adv = adapter
        .advertise(advertisement(&ctx.device_name))
        .await
        .context("registering BLE advertisement")?;
    let mut events = pin!(
        adapter
            .events()
            .await
            .context("subscribing to adapter events")?
    );

    tracing::info!(
        adapter = adapter.name(),
        name = %ctx.device_name,
        ip = ?tracker.current().ip,
        "BLE IP discovery service ready"
    );

    let mut tick = interval(POLL_INTERVAL);
    tick.set_missed_tick_behavior(MissedTickBehavior::Delay);
    tick.tick().await; // The first tick completes immediately.

    loop {
        tokio::select! {
            _ = tick.tick() => {
                if !adapter.is_powered().await.context("checking Bluetooth adapter state")? {
                    bail!("Bluetooth adapter {} was powered off", adapter.name());
                }
                let info = compute_info(ctx).await?;
                let json = info.to_json_bytes();
                if let Some(counter) = tracker.update(info) {
                    *ctx.info_json.write().unwrap_or_else(PoisonError::into_inner) = json;
                    counter_tx.send_replace(counter);
                    tracing::info!(ip = ?tracker.current().ip, counter, "network info changed");
                }
            }
            event = events.next() => match event {
                Some(AdapterEvent::DeviceRemoved(address)) => {
                    lock(&ctx.auth).revoke(&device_key(address.0));
                }
                Some(_) => {}
                None => bail!("Bluetooth adapter {} was removed", adapter.name()),
            },
        }
    }
}

/// `current_net_info` enumerates interfaces with a blocking syscall, so it
/// runs on the blocking pool. Interfaces with a hotspot enabled are skipped
/// (their address is the hotspot gateway, unreachable for the phone).
async fn compute_info(ctx: &Ctx) -> anyhow::Result<NetInfo> {
    let (bind_addr, iface) = (ctx.bind_addr, ctx.iface.clone());
    let exclude = ctx.services.wifi.hotspot_ifaces();
    tokio::task::spawn_blocking(move || current_net_info(bind_addr, iface.as_deref(), &exclude))
        .await
        .context("network info task failed")
}

fn advertisement(device_name: &str) -> Advertisement {
    Advertisement {
        service_uuids: [Uuid::from_u128(SERVICE_UUID)].into_iter().collect(),
        discoverable: Some(true),
        local_name: Some(device_name.to_owned()),
        min_interval: Some(ADV_MIN_INTERVAL),
        max_interval: Some(ADV_MAX_INTERVAL),
        ..Default::default()
    }
}

fn application(
    ctx: &Arc<Ctx>,
    adapter: &Adapter,
    counter_tx: &watch::Sender<u32>,
    alive: &watch::Receiver<()>,
) -> Application {
    let (auth_ctx, auth_adapter, auth_alive) = (ctx.clone(), adapter.clone(), alive.clone());
    let info_ctx = ctx.clone();
    let (notify_tx, notify_alive) = (counter_tx.clone(), alive.clone());

    let auth = Characteristic {
        uuid: Uuid::from_u128(AUTH_UUID),
        write: Some(CharacteristicWrite {
            write: true,
            encrypt_write: true,
            method: CharacteristicWriteMethod::Fun(Box::new(move |value, req| {
                let result = handle_auth(&auth_ctx, &auth_adapter, &auth_alive, &value, &req);
                async move { result }.boxed()
            })),
            ..Default::default()
        }),
        ..Default::default()
    };

    let info = Characteristic {
        uuid: Uuid::from_u128(INFO_UUID),
        read: Some(CharacteristicRead {
            read: true,
            encrypt_read: true,
            fun: Box::new(move |req| {
                let result = handle_info_read(&info_ctx, &req);
                async move { result }.boxed()
            }),
            ..Default::default()
        }),
        ..Default::default()
    };

    let changed = Characteristic {
        uuid: Uuid::from_u128(CHANGED_UUID),
        notify: Some(CharacteristicNotify {
            notify: true,
            method: CharacteristicNotifyMethod::Fun(Box::new(move |notifier| {
                let counter = notify_tx.subscribe();
                let alive = notify_alive.clone();
                async move {
                    tokio::spawn(notify_loop(notifier, counter, alive));
                }
                .boxed()
            })),
            ..Default::default()
        }),
        ..Default::default()
    };

    let token_ctx = ctx.clone();
    let token = Characteristic {
        uuid: Uuid::from_u128(TOKEN_UUID),
        read: Some(CharacteristicRead {
            read: true,
            encrypt_read: true,
            fun: Box::new(move |req| {
                let result = handle_token_read(&token_ctx, &req);
                async move { result }.boxed()
            }),
            ..Default::default()
        }),
        ..Default::default()
    };

    let command_ctx = ctx.clone();
    let wifi_command = Characteristic {
        uuid: Uuid::from_u128(WIFI_COMMAND_UUID),
        write: Some(CharacteristicWrite {
            write: true,
            encrypt_write: true,
            method: CharacteristicWriteMethod::Fun(Box::new(move |value, req| {
                let result = handle_wifi_command(&command_ctx, &value, &req);
                async move { result }.boxed()
            })),
            ..Default::default()
        }),
        ..Default::default()
    };

    let result_ctx = ctx.clone();
    let wifi_result = Characteristic {
        uuid: Uuid::from_u128(WIFI_RESULT_UUID),
        read: Some(CharacteristicRead {
            read: true,
            encrypt_read: true,
            fun: Box::new(move |req| {
                let result = handle_wifi_result_read(&result_ctx, &req);
                async move { result }.boxed()
            }),
            ..Default::default()
        }),
        ..Default::default()
    };

    Application {
        services: vec![Service {
            uuid: Uuid::from_u128(SERVICE_UUID),
            primary: true,
            characteristics: vec![auth, info, changed, token, wifi_command, wifi_result],
            ..Default::default()
        }],
        ..Default::default()
    }
}

/// Auth write: checks the PIN for the writing device. The value is never logged.
fn handle_auth(
    ctx: &Arc<Ctx>,
    adapter: &Adapter,
    alive: &watch::Receiver<()>,
    value: &[u8],
    req: &CharacteristicWriteRequest,
) -> ReqResult<()> {
    if req.offset != 0 {
        return Err(ReqError::InvalidOffset);
    }
    let key = device_key(req.device_address.0);
    let result = lock(&ctx.auth).authorize(&key, value, Instant::now());
    match result {
        Ok(needs_watcher) => {
            tracing::info!(device = %key, "BLE device authorized");
            if needs_watcher {
                spawn_disconnect_watcher(ctx, adapter, req.device_address, key, alive);
            }
            Ok(())
        }
        Err(AuthError::WrongPin) => {
            tracing::warn!(device = %key, "BLE auth failed: wrong PIN");
            Err(ReqError::NotAuthorized)
        }
        Err(AuthError::Locked) => {
            tracing::warn!(device = %key, "BLE auth rejected: locked out");
            Err(ReqError::NotAuthorized)
        }
    }
}

/// Info read: PIN-gated `NetInfo` JSON, honoring the long-read offset.
fn handle_info_read(ctx: &Ctx, req: &CharacteristicReadRequest) -> ReqResult<Vec<u8>> {
    let key = device_key(req.device_address.0);
    if !lock(&ctx.auth).is_authorized(&key, Instant::now()) {
        tracing::debug!(device = %key, "BLE info read rejected: not authorized");
        return Err(ReqError::NotAuthorized);
    }
    let json = ctx.info_json.read().unwrap_or_else(PoisonError::into_inner);
    slice_at_offset(&json, req.offset).map_err(|_| ReqError::InvalidOffset)
}

/// Token read: PIN-gated API token (UTF-8), honoring the long-read offset.
/// The token is never logged.
fn handle_token_read(ctx: &Ctx, req: &CharacteristicReadRequest) -> ReqResult<Vec<u8>> {
    let key = device_key(req.device_address.0);
    if !lock(&ctx.auth).is_authorized(&key, Instant::now()) {
        tracing::debug!(device = %key, "BLE token read rejected: not authorized");
        return Err(ReqError::NotAuthorized);
    }
    slice_at_offset(ctx.services.token.expose().as_bytes(), req.offset)
        .map_err(|_| ReqError::InvalidOffset)
}

fn map_access_error(err: CommandAccessError) -> ReqError {
    match err {
        CommandAccessError::NotAuthorized => ReqError::NotAuthorized,
        CommandAccessError::InvalidOffset => ReqError::InvalidOffset,
        CommandAccessError::TooManyDevices => ReqError::Failed,
    }
}

/// WifiCommand write: PIN-gated; reassembles the command and, once complete,
/// runs it in the background. The payload (may hold a password) is never
/// logged.
fn handle_wifi_command(
    ctx: &Arc<Ctx>,
    value: &[u8],
    req: &CharacteristicWriteRequest,
) -> ReqResult<()> {
    let key = device_key(req.device_address.0);
    let action = lock(&ctx.auth)
        .command_write(&key, req.offset, value, Instant::now())
        .map_err(|err| {
            tracing::debug!(device = %key, ?err, "BLE Wi-Fi command write rejected");
            map_access_error(err)
        })?;
    let WriteAction::Run { ticket, command } = action else {
        return Ok(());
    };
    let op = command.op().as_str();
    tracing::info!(device = %key, op, "BLE Wi-Fi command");
    let ctx = ctx.clone();
    tokio::spawn(async move {
        let execution = execute(&ctx.services.wifi, command).await;
        if let Some(task) = execution.task {
            tokio::spawn(task);
        }
        lock(&ctx.auth).command_complete(&key, ticket, execution.outcome);
        tracing::debug!(device = %key, op, "BLE Wi-Fi command finished");
    });
    Ok(())
}

/// WifiResult read: PIN-gated; this device's last result, honoring the
/// long-read offset.
fn handle_wifi_result_read(ctx: &Ctx, req: &CharacteristicReadRequest) -> ReqResult<Vec<u8>> {
    let key = device_key(req.device_address.0);
    lock(&ctx.auth)
        .command_result(&key, req.offset, Instant::now())
        .map_err(|err| {
            tracing::debug!(device = %key, ?err, "BLE Wi-Fi result read rejected");
            map_access_error(err)
        })
}

/// Sends the change counter to one notification session until the client
/// unsubscribes, a send fails, or the BlueZ session ends.
async fn notify_loop(
    mut notifier: CharacteristicNotifier,
    mut counter: watch::Receiver<u32>,
    mut alive: watch::Receiver<()>,
) {
    tracing::debug!("Changed: notification session started");
    let mut stopped = pin!(notifier.stopped());
    loop {
        tokio::select! {
            res = counter.changed() => {
                if res.is_err() {
                    break;
                }
                let value = encode_counter(*counter.borrow_and_update());
                if let Err(err) = notifier.notify(value).await {
                    tracing::debug!("Changed: notification failed: {err}");
                    break;
                }
            }
            () = &mut stopped => break,
            _ = alive.changed() => break,
        }
    }
    tracing::debug!("Changed: notification session ended");
}

/// Spawns the device's disconnect watcher (the caller has claimed it via
/// [`AuthState::authorize`]). It revokes the authorization when the device
/// disconnects, is removed, or the BlueZ session ends.
fn spawn_disconnect_watcher(
    ctx: &Arc<Ctx>,
    adapter: &Adapter,
    address: Address,
    key: String,
    alive: &watch::Receiver<()>,
) {
    let (ctx, adapter, mut alive) = (ctx.clone(), adapter.clone(), alive.clone());
    tokio::spawn(async move {
        let reason = tokio::select! {
            res = wait_disconnected(&adapter, address) => match res {
                Ok(()) => "disconnected".to_owned(),
                Err(err) => format!("disconnect watch failed: {err}"),
            },
            _ = alive.changed() => "BLE session ended".to_owned(),
        };
        // Revoke and release the claim atomically (one lock), so a
        // concurrent re-auth either is revoked here or starts a new watcher.
        lock(&ctx.auth).watcher_ended(&key);
        tracing::info!(device = %key, reason, "BLE device authorization revoked");
    });
}

/// Resolves when the device is disconnected (or removed).
async fn wait_disconnected(adapter: &Adapter, address: Address) -> bluer::Result<()> {
    let device = adapter.device(address)?;
    // Subscribe before checking the state, so no disconnect is missed.
    let mut events = pin!(device.events().await?);
    if !device.is_connected().await? {
        return Ok(());
    }
    while let Some(event) = events.next().await {
        if let DeviceEvent::PropertyChanged(DeviceProperty::Connected(false)) = event {
            return Ok(());
        }
    }
    Ok(())
}
