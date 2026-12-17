//! BLE IP discovery and Wi-Fi provisioning: a GATT service that lets a phone
//! read the Pi's private IPv4 + HTTP port and API token, and manage its
//! Wi-Fi interfaces, after unlocking it with a PIN.
//!
//! The BlueZ-specific parts (`gatt`, `agent`) compile only on Linux. The
//! helpers in this file and in `wifi_cmd` are plain code without BlueZ
//! types, so they are unit-tested on every platform.
#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

#[cfg(target_os = "linux")]
mod agent;
#[cfg(target_os = "linux")]
mod gatt;
mod wifi_cmd;

#[cfg(target_os = "linux")]
pub use gatt::run;

use std::{
    collections::HashSet,
    sync::Arc,
    time::{Duration, Instant},
};

use rpi_netmgr_core::{
    discovery::NetInfo,
    pin::{AuthError, PinGuard},
    token::ApiToken,
    wifi::WifiService,
};

use wifi_cmd::{CommandStates, CommandWriteError, Outcome, Ticket, WriteAction};

/// Primary service UUID (also advertised).
pub const SERVICE_UUID: u128 = 0xa31e6862_9a2c_4234_b5bc_523417029d07;
/// Auth characteristic: write the PIN (encrypted write).
pub const AUTH_UUID: u128 = 0xc995da7b_86ce_4f0a_ab3d_74b4ce7f0ce7;
/// Info characteristic: read `NetInfo` JSON (encrypted read, PIN-gated).
pub const INFO_UUID: u128 = 0x7a1f3e51_1df0_4622_ad4b_8c678091a806;
/// Changed characteristic: notify a `u32` LE change counter.
pub const CHANGED_UUID: u128 = 0x6aca32c7_3df0_47be_80b1_e9451d2a4880;
/// Token characteristic: read the HTTP API token, UTF-8 (encrypted read,
/// PIN-gated, long read).
pub const TOKEN_UUID: u128 = 0x0dc1b7a4_cc59_477e_b9c6_7e294d73d4d4;
/// WifiCommand characteristic: write a JSON command (encrypted write,
/// PIN-gated, offset writes reassembled, max 512 B).
pub const WIFI_COMMAND_UUID: u128 = 0xbeca2b18_bfaa_4155_acaf_9545ec06f48c;
/// WifiResult characteristic: read this device's last result JSON
/// (encrypted read, PIN-gated, long read, ≤ 512 B).
pub const WIFI_RESULT_UUID: u128 = 0x9f0d6784_dd13_4139_8edc_43f71049669c;

/// Services the BLE GATT server uses besides network info.
#[derive(Debug, Clone)]
pub struct BleServices {
    pub wifi: Arc<WifiService>,
    pub token: Arc<ApiToken>,
}

/// How often the network info is recomputed.
pub const POLL_INTERVAL: Duration = Duration::from_secs(5);
/// Delay before re-initializing BLE after a failure.
pub const RETRY_DELAY: Duration = Duration::from_secs(30);

/// Minimum BLE advertising interval.
///
/// On a Pi 3, Wi-Fi and Bluetooth share one radio, so many advertisements
/// get lost. With BlueZ's default (~1.28 s) interval, phones missed the Pi
/// entirely during short scans. 100–150 ms is a common interval for
/// connectable devices and costs only a little extra radio time.
pub const ADV_MIN_INTERVAL: Duration = Duration::from_millis(100);
/// Maximum BLE advertising interval (see [`ADV_MIN_INTERVAL`]).
pub const ADV_MAX_INTERVAL: Duration = Duration::from_millis(150);

/// The read `offset` lies past the end of the value (ATT "Invalid Offset").
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InvalidOffset;

/// Returns `value[offset..]` for a (long) GATT read. `offset == len` yields an
/// empty value; `offset > len` is an error.
pub fn slice_at_offset(value: &[u8], offset: u16) -> Result<Vec<u8>, InvalidOffset> {
    value
        .get(usize::from(offset)..)
        .map(<[u8]>::to_vec)
        .ok_or(InvalidOffset)
}

/// Payload of the Changed characteristic: 4-byte little-endian counter.
pub fn encode_counter(counter: u32) -> Vec<u8> {
    counter.to_le_bytes().to_vec()
}

/// Key used for a BLE device in the `PinGuard`: `AA:BB:CC:DD:EE:FF`
/// (upper-case hex, same as BlueZ's address format).
pub fn device_key(address: [u8; 6]) -> String {
    let [a, b, c, d, e, f] = address;
    format!("{a:02X}:{b:02X}:{c:02X}:{d:02X}:{e:02X}:{f:02X}")
}

/// Tracks the last reported `NetInfo` and the change counter sent over the
/// Changed characteristic.
#[derive(Debug, Clone)]
pub struct ChangeTracker {
    current: NetInfo,
    counter: u32,
}

impl ChangeTracker {
    pub fn new(initial: NetInfo) -> Self {
        Self {
            current: initial,
            counter: 0,
        }
    }

    pub fn current(&self) -> &NetInfo {
        &self.current
    }

    pub fn counter(&self) -> u32 {
        self.counter
    }

    /// Stores `info`. If it differs from the previous value, bumps the counter
    /// (wrapping) and returns the new value.
    pub fn update(&mut self, info: NetInfo) -> Option<u32> {
        if info == self.current {
            return None;
        }
        self.current = info;
        self.counter = self.counter.wrapping_add(1);
        Some(self.counter)
    }
}

/// A WifiCommand / WifiResult access was rejected.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CommandAccessError {
    /// The device isn't authorized (ATT "Insufficient Authorization").
    NotAuthorized,
    /// Bad write or read offset (ATT "Invalid Offset").
    InvalidOffset,
    /// Too many devices hold command state (ATT "Unlikely Error").
    TooManyDevices,
}

/// PIN guard, the set of devices that have a disconnect watcher, and each
/// device's Wi-Fi command state.
///
/// All live behind one lock, so "authorize + claim a watcher" and
/// "revoke + release the watcher" are atomic with respect to each other. That
/// rules out an authorized device without a running watcher: either the
/// re-auth sees the old watcher's claim (and that watcher has not revoked
/// yet, so it will), or it sees no claim and starts a new watcher. Every
/// revoke also drops the device's command state, and command access checks
/// the authorization under the same lock.
#[derive(Debug)]
pub struct AuthState {
    guard: PinGuard,
    watched: HashSet<String>,
    commands: CommandStates,
}

impl AuthState {
    pub fn new(guard: PinGuard) -> Self {
        Self {
            guard,
            watched: HashSet::new(),
            commands: CommandStates::default(),
        }
    }

    /// A WifiCommand write from `device` (PIN-gated). The caller runs a
    /// returned [`WriteAction::Run`] and reports back via
    /// [`Self::command_complete`].
    pub fn command_write(
        &mut self,
        device: &str,
        offset: u16,
        data: &[u8],
        now: Instant,
    ) -> Result<WriteAction, CommandAccessError> {
        if !self.guard.is_authorized(device, now) {
            return Err(CommandAccessError::NotAuthorized);
        }
        let guard = &mut self.guard;
        // To make room, drop the state of devices that are no longer
        // authorized (e.g. their authorization expired).
        self.commands
            .write(device, offset, data, |other| {
                !guard.is_authorized(other, now)
            })
            .map_err(|e| match e {
                CommandWriteError::InvalidOffset => CommandAccessError::InvalidOffset,
                CommandWriteError::TooManyDevices => CommandAccessError::TooManyDevices,
            })
    }

    /// Stores the outcome of a command started by [`Self::command_write`].
    pub fn command_complete(&mut self, device: &str, ticket: Ticket, outcome: Outcome) {
        self.commands.complete(device, ticket, outcome);
    }

    /// A WifiResult read from `device` (PIN-gated, long read).
    pub fn command_result(
        &mut self,
        device: &str,
        offset: u16,
        now: Instant,
    ) -> Result<Vec<u8>, CommandAccessError> {
        if !self.guard.is_authorized(device, now) {
            return Err(CommandAccessError::NotAuthorized);
        }
        self.commands
            .read(device, offset)
            .map_err(|InvalidOffset| CommandAccessError::InvalidOffset)
    }

    /// Checks `attempt` for `device`. On success returns `true` if the caller
    /// must start a disconnect watcher for it (none is running yet).
    pub fn authorize(
        &mut self,
        device: &str,
        attempt: &[u8],
        now: Instant,
    ) -> Result<bool, AuthError> {
        self.guard.try_auth(device, attempt, now)?;
        Ok(self.watched.insert(device.to_owned()))
    }

    pub fn is_authorized(&mut self, device: &str, now: Instant) -> bool {
        self.guard.is_authorized(device, now)
    }

    /// Called by the device's watcher when it ends (disconnect, removal or
    /// session end): revokes the authorization, drops the command state and
    /// releases the claim.
    pub fn watcher_ended(&mut self, device: &str) {
        self.guard.revoke(device);
        self.commands.remove(device);
        self.watched.remove(device);
    }

    /// Revokes the authorization and drops the command state. The watcher
    /// (if any) keeps its claim and releases it via [`Self::watcher_ended`].
    pub fn revoke(&mut self, device: &str) {
        self.guard.revoke(device);
        self.commands.remove(device);
    }
}
