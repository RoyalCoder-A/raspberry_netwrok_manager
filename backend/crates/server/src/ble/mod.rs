//! BLE IP discovery: a GATT service that lets a phone read the Pi's private
//! IPv4 + HTTP port after unlocking it with a PIN.
//!
//! The BlueZ-specific parts (`gatt`, `agent`) compile only on Linux. The
//! helpers in this file are plain functions without BlueZ types, so they are
//! unit-tested on every platform.
#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

#[cfg(target_os = "linux")]
mod agent;
#[cfg(target_os = "linux")]
mod gatt;

#[cfg(target_os = "linux")]
pub use gatt::run;

use std::{
    collections::HashSet,
    time::{Duration, Instant},
};

use rpi_netmgr_core::{
    discovery::NetInfo,
    pin::{AuthError, PinGuard},
};

/// Primary service UUID (also advertised).
pub const SERVICE_UUID: u128 = 0xa31e6862_9a2c_4234_b5bc_523417029d07;
/// Auth characteristic: write the PIN (encrypted write).
pub const AUTH_UUID: u128 = 0xc995da7b_86ce_4f0a_ab3d_74b4ce7f0ce7;
/// Info characteristic: read `NetInfo` JSON (encrypted read, PIN-gated).
pub const INFO_UUID: u128 = 0x7a1f3e51_1df0_4622_ad4b_8c678091a806;
/// Changed characteristic: notify a `u32` LE change counter.
pub const CHANGED_UUID: u128 = 0x6aca32c7_3df0_47be_80b1_e9451d2a4880;

/// How often the network info is recomputed.
pub const POLL_INTERVAL: Duration = Duration::from_secs(5);
/// Delay before re-initializing BLE after a failure.
pub const RETRY_DELAY: Duration = Duration::from_secs(30);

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

/// PIN guard plus the set of devices that have a disconnect watcher.
///
/// Both live behind one lock, so "authorize + claim a watcher" and
/// "revoke + release the watcher" are atomic with respect to each other. That
/// rules out an authorized device without a running watcher: either the
/// re-auth sees the old watcher's claim (and that watcher has not revoked
/// yet, so it will), or it sees no claim and starts a new watcher.
#[derive(Debug)]
pub struct AuthState {
    guard: PinGuard,
    watched: HashSet<String>,
}

impl AuthState {
    pub fn new(guard: PinGuard) -> Self {
        Self {
            guard,
            watched: HashSet::new(),
        }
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
    /// session end): revokes the authorization and releases the claim.
    pub fn watcher_ended(&mut self, device: &str) {
        self.guard.revoke(device);
        self.watched.remove(device);
    }

    /// Revokes the authorization only. The watcher (if any) keeps its claim
    /// and releases it via [`Self::watcher_ended`].
    pub fn revoke(&mut self, device: &str) {
        self.guard.revoke(device);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PIN: &str = "123456";

    fn auth_state() -> AuthState {
        AuthState::new(PinGuard::new(PIN).unwrap())
    }

    #[test]
    fn auth_state_claims_watcher_once() {
        let mut s = auth_state();
        let now = Instant::now();
        assert_eq!(s.authorize("a", b"000000", now), Err(AuthError::WrongPin));
        assert!(!s.is_authorized("a", now));
        // Wrong PIN claims no watcher: the first success does.
        assert_eq!(s.authorize("a", PIN.as_bytes(), now), Ok(true));
        assert!(s.is_authorized("a", now));
        // Re-auth while the watcher runs: no second watcher.
        assert_eq!(s.authorize("a", PIN.as_bytes(), now), Ok(false));
        // Other devices are independent.
        assert_eq!(s.authorize("b", PIN.as_bytes(), now), Ok(true));
    }

    #[test]
    fn auth_state_watcher_end_revokes_and_releases() {
        let mut s = auth_state();
        let now = Instant::now();
        assert_eq!(s.authorize("a", PIN.as_bytes(), now), Ok(true));
        s.watcher_ended("a");
        assert!(!s.is_authorized("a", now));
        // After the watcher ended, a re-auth must start a new one.
        assert_eq!(s.authorize("a", PIN.as_bytes(), now), Ok(true));
        assert!(s.is_authorized("a", now));
    }

    #[test]
    fn auth_state_revoke_keeps_watcher_claim() {
        let mut s = auth_state();
        let now = Instant::now();
        assert_eq!(s.authorize("a", PIN.as_bytes(), now), Ok(true));
        s.revoke("a");
        assert!(!s.is_authorized("a", now));
        // The watcher still runs, so re-auth doesn't start another one; its
        // later end revokes this re-auth too (fail-closed).
        assert_eq!(s.authorize("a", PIN.as_bytes(), now), Ok(false));
        s.watcher_ended("a");
        assert!(!s.is_authorized("a", now));
    }

    fn uuid_string(u: u128) -> String {
        let h = format!("{u:032x}");
        format!(
            "{}-{}-{}-{}-{}",
            &h[0..8],
            &h[8..12],
            &h[12..16],
            &h[16..20],
            &h[20..32]
        )
    }

    #[test]
    fn uuids_match_contract() {
        assert_eq!(
            uuid_string(SERVICE_UUID),
            "a31e6862-9a2c-4234-b5bc-523417029d07"
        );
        assert_eq!(
            uuid_string(AUTH_UUID),
            "c995da7b-86ce-4f0a-ab3d-74b4ce7f0ce7"
        );
        assert_eq!(
            uuid_string(INFO_UUID),
            "7a1f3e51-1df0-4622-ad4b-8c678091a806"
        );
        assert_eq!(
            uuid_string(CHANGED_UUID),
            "6aca32c7-3df0-47be-80b1-e9451d2a4880"
        );
    }

    #[test]
    fn offset_slicing() {
        let v = b"{\"ip\":null}";
        assert_eq!(slice_at_offset(v, 0).unwrap(), v.to_vec());
        assert_eq!(slice_at_offset(v, 3).unwrap(), v[3..].to_vec());
        assert_eq!(
            slice_at_offset(v, v.len() as u16).unwrap(),
            Vec::<u8>::new()
        );
        assert_eq!(slice_at_offset(v, v.len() as u16 + 1), Err(InvalidOffset));
        assert_eq!(slice_at_offset(v, u16::MAX), Err(InvalidOffset));
        assert_eq!(slice_at_offset(&[], 0).unwrap(), Vec::<u8>::new());
        assert_eq!(slice_at_offset(&[], 1), Err(InvalidOffset));
    }

    #[test]
    fn counter_encoding_is_le_u32() {
        assert_eq!(encode_counter(0), vec![0, 0, 0, 0]);
        assert_eq!(encode_counter(1), vec![1, 0, 0, 0]);
        assert_eq!(encode_counter(0x0403_0201), vec![1, 2, 3, 4]);
        assert_eq!(encode_counter(u32::MAX), vec![0xff; 4]);
    }

    #[test]
    fn device_key_format() {
        assert_eq!(
            device_key([0x00, 0x1a, 0x7d, 0xda, 0x71, 0x0b]),
            "00:1A:7D:DA:71:0B"
        );
        assert_ne!(
            device_key([1, 2, 3, 4, 5, 6]),
            device_key([6, 5, 4, 3, 2, 1])
        );
    }

    fn info(ip: Option<&str>) -> NetInfo {
        NetInfo {
            ip: ip.map(|s| s.parse().unwrap()),
            port: 8080,
            version: "0.1.0",
        }
    }

    #[test]
    fn change_tracker_bumps_only_on_change() {
        let mut t = ChangeTracker::new(info(None));
        assert_eq!(t.counter(), 0);
        assert_eq!(t.update(info(None)), None);
        assert_eq!(t.update(info(Some("192.168.1.20"))), Some(1));
        assert_eq!(t.current(), &info(Some("192.168.1.20")));
        assert_eq!(t.update(info(Some("192.168.1.20"))), None);
        assert_eq!(t.update(info(Some("10.0.0.2"))), Some(2));
        assert_eq!(t.update(info(None)), Some(3));
        assert_eq!(t.counter(), 3);
    }

    #[test]
    fn change_tracker_counter_wraps() {
        let mut t = ChangeTracker::new(info(None));
        t.counter = u32::MAX;
        assert_eq!(t.update(info(Some("10.0.0.1"))), Some(0));
    }
}
