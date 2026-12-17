//! Pairing agent for the headless Pi: our own `org.bluez.Agent1` over zbus.
//!
//! Why not bluer's `Agent`: bluer 0.17 derives the BlueZ IO capability from
//! which handlers are set and can't be overridden. Setting
//! `request_authorization` or `request_confirmation` turns it into
//! `DisplayYesNo`, so a phone that asks for MITM protection (Android does by
//! default) gets numeric comparison and shows a 6-digit code. Leaving every
//! handler unset keeps `NoInputNoOutput`, but then bluer answers `Rejected`
//! to everything, including the confirmation BlueZ always asks for in Just
//! Works pairing, so pairing fails.
//!
//! How Just Works pairing reaches the agent with `NoInputNoOutput`: the
//! kernel (`net/bluetooth/smp.c`) picks Just Works for every peer and still
//! sends a user-confirm request with `confirm_hint = 1`. For an incoming
//! pairing bluetoothd (`device_confirm_passkey`) turns that into
//! `RequestAuthorization`. With this capability `RequestConfirmation` is not
//! expected, but it is accepted as a safeguard.
//!
//! Exception: re-pairing while the Pi still has a stale bond for the phone
//! (e.g. the user tapped "Forget device" on the phone). bluetoothd applies
//! its `JustWorksRepairing` policy (default `never`) before asking the agent
//! and rejects the pairing; the app then shows "Bluetooth error". Fix: run
//! `bluetoothctl remove <phone-addr>` on the Pi, or set
//! `JustWorksRepairing = confirm` so this agent decides (see backend README).
//!
//! Security: pairing only gives the phone an encrypted link. Access to
//! anything sensitive is gated by the app PIN on the Auth characteristic, not
//! by pairing, so accepting Just Works pairing without asking is fine. PIN
//! code, passkey and service-authorization requests are rejected.

use bluer::Session;
use zbus::{Connection, DBusError, ObjectPath, OwnedObjectPath, interface, proxy};

/// Object path our agent is served at (on our own D-Bus connection).
const AGENT_PATH: &str = "/com/rpinetmgr/agent";
/// IO capability we register with. Gives Just Works pairing (no passkey).
const CAPABILITY: &str = "NoInputNoOutput";

#[proxy(
    interface = "org.bluez.AgentManager1",
    default_service = "org.bluez",
    default_path = "/org/bluez"
)]
trait AgentManager {
    fn register_agent(&self, agent: &ObjectPath<'_>, capability: &str) -> zbus::Result<()>;
    fn request_default_agent(&self, agent: &ObjectPath<'_>) -> zbus::Result<()>;
    fn unregister_agent(&self, agent: &ObjectPath<'_>) -> zbus::Result<()>;
}

/// Error replies of the agent (`org.bluez.Error.*`).
#[derive(Debug, DBusError)]
#[zbus(prefix = "org.bluez.Error")]
enum AgentError {
    Rejected,
}

/// The served `org.bluez.Agent1` object. Every request is answered right
/// away, so `Cancel` has nothing to cancel.
struct PairingAgent;

#[interface(name = "org.bluez.Agent1")]
impl PairingAgent {
    #[zbus(name = "Release")]
    fn release(&self) {
        tracing::info!("pairing agent released by bluetoothd");
    }

    #[zbus(name = "RequestPinCode")]
    fn request_pin_code(&self, _device: OwnedObjectPath) -> Result<String, AgentError> {
        Err(AgentError::Rejected)
    }

    #[zbus(name = "DisplayPinCode")]
    fn display_pin_code(
        &self,
        _device: OwnedObjectPath,
        _pincode: String,
    ) -> Result<(), AgentError> {
        Err(AgentError::Rejected)
    }

    #[zbus(name = "RequestPasskey")]
    fn request_passkey(&self, _device: OwnedObjectPath) -> Result<u32, AgentError> {
        Err(AgentError::Rejected)
    }

    #[zbus(name = "DisplayPasskey")]
    fn display_passkey(
        &self,
        _device: OwnedObjectPath,
        _passkey: u32,
        _entered: u16,
    ) -> Result<(), AgentError> {
        Err(AgentError::Rejected)
    }

    /// Safeguard only (not expected with `NoInputNoOutput`). The passkey is
    /// never logged.
    #[zbus(name = "RequestConfirmation")]
    fn request_confirmation(&self, device: OwnedObjectPath, _passkey: u32) {
        tracing::info!(device = %device.as_str(), "accepting pairing confirmation");
    }

    /// Just Works pairing: accept.
    #[zbus(name = "RequestAuthorization")]
    fn request_authorization(&self, device: OwnedObjectPath) {
        tracing::info!(device = %device.as_str(), "accepting Just Works pairing");
    }

    #[zbus(name = "AuthorizeService")]
    fn authorize_service(&self, _device: OwnedObjectPath, _uuid: String) -> Result<(), AgentError> {
        Err(AgentError::Rejected)
    }

    #[zbus(name = "Cancel")]
    fn cancel(&self) {}
}

/// Keeps the agent registered. Dropping it unregisters the agent and, once
/// that call finishes, closes the D-Bus connection (bluetoothd also drops the
/// agent when our connection goes away).
pub struct AgentHandle {
    conn: Connection,
}

impl Drop for AgentHandle {
    fn drop(&mut self) {
        let conn = self.conn.clone();
        // `Drop` can't await. If no runtime is running anymore, the
        // connection just closes, which also unregisters the agent.
        if let Ok(rt) = tokio::runtime::Handle::try_current() {
            rt.spawn(async move {
                if let Err(e) = unregister(&conn).await {
                    tracing::debug!(error = %e, "unregistering pairing agent failed");
                }
            });
        }
    }
}

async fn unregister(conn: &Connection) -> zbus::Result<()> {
    let path = ObjectPath::try_from(AGENT_PATH)?;
    AgentManagerProxy::new(conn)
        .await?
        .unregister_agent(&path)
        .await
}

/// Serves our agent on a new system-bus connection and registers it with
/// bluetoothd as the default agent with capability `NoInputNoOutput`.
///
/// Call once per BLE session (the caller re-runs this after a bluetoothd
/// restart). `_session` is unused: the agent needs its own zbus connection,
/// the parameter keeps the call tied to a live bluer session.
pub async fn register(_session: &Session) -> zbus::Result<AgentHandle> {
    let conn = zbus::connection::Builder::system()
        .serve_at(AGENT_PATH, PairingAgent)
        .build()
        .await?;
    // From here on the handle owns the connection, so an error below still
    // unregisters (best effort) and closes it.
    let handle = AgentHandle { conn };
    let path = ObjectPath::try_from(AGENT_PATH)?;
    let manager = AgentManagerProxy::new(&handle.conn).await?;
    manager.register_agent(&path, CAPABILITY).await?;
    manager.request_default_agent(&path).await?;
    tracing::info!(capability = CAPABILITY, "pairing agent registered");
    Ok(handle)
}
