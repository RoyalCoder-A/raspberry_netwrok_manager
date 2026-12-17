//! App-level PIN check for BLE clients, with lockout and rate limiting.
//!
//! Time is passed in as an [`Instant`], so behavior is deterministic in tests.
//! Device keys are plain strings (for example a BLE address), so this module
//! has no BlueZ dependency.

use std::collections::{HashMap, VecDeque};
use std::fmt;
use std::time::{Duration, Instant};

use crate::{Error, Result};

/// Allowed PIN length (ASCII digits).
pub const PIN_MIN_LEN: usize = 6;
pub const PIN_MAX_LEN: usize = 16;
/// Failures per device before it is locked.
pub const MAX_DEVICE_FAILURES: u32 = 5;
/// First lockout duration; doubles per subsequent lockout.
pub const BASE_LOCKOUT: Duration = Duration::from_secs(60);
/// Upper bound for a device lockout.
pub const MAX_LOCKOUT: Duration = Duration::from_secs(15 * 60);
/// Max failures across all devices within [`GLOBAL_WINDOW`].
pub const GLOBAL_MAX_FAILURES: usize = 20;
/// Rolling window for the global failure limit.
pub const GLOBAL_WINDOW: Duration = Duration::from_secs(5 * 60);
/// How long a successful authorization stays valid.
pub const AUTH_TTL: Duration = Duration::from_secs(30 * 60);
/// Idle time after which an unlocked device's failure history is forgotten.
pub const DEVICE_STATE_RETENTION: Duration = Duration::from_secs(60 * 60);

/// Why an auth attempt was rejected.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
pub enum AuthError {
    #[error("wrong PIN")]
    WrongPin,
    #[error("too many failed attempts, try again later")]
    Locked,
}

#[derive(Debug, Default)]
struct DeviceState {
    /// Failures since the last lockout or success.
    failures: u32,
    /// Number of lockouts so far (drives the backoff).
    lockouts: u32,
    locked_until: Option<Instant>,
    last_failure: Option<Instant>,
}

/// Checks PIN attempts and tracks which devices are authorized.
///
/// Memory is bounded: failure entries are only created for attempts that
/// count against the global limit (at most [`GLOBAL_MAX_FAILURES`] per
/// [`GLOBAL_WINDOW`]) and are pruned after [`DEVICE_STATE_RETENTION`];
/// authorizations are pruned after [`AUTH_TTL`].
pub struct PinGuard {
    pin: Vec<u8>,
    devices: HashMap<String, DeviceState>,
    authorized: HashMap<String, Instant>,
    global_failures: VecDeque<Instant>,
}

impl fmt::Debug for PinGuard {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PinGuard")
            .field("pin", &"<redacted>")
            .field("tracked_devices", &self.devices.len())
            .field("authorized_devices", &self.authorized.len())
            .field("recent_failures", &self.global_failures.len())
            .finish()
    }
}

impl PinGuard {
    /// Creates a guard for `pin`, which must be 6–16 ASCII digits.
    pub fn new(pin: &str) -> Result<Self> {
        if !(PIN_MIN_LEN..=PIN_MAX_LEN).contains(&pin.len()) {
            return Err(Error::InvalidInput(format!(
                "PIN must be {PIN_MIN_LEN}-{PIN_MAX_LEN} digits"
            )));
        }
        if !pin.bytes().all(|b| b.is_ascii_digit()) {
            return Err(Error::InvalidInput("PIN must contain only digits".into()));
        }
        Ok(Self {
            pin: pin.as_bytes().to_vec(),
            devices: HashMap::new(),
            authorized: HashMap::new(),
            global_failures: VecDeque::new(),
        })
    }

    /// Checks `attempt` for `device`. On success the device is authorized and
    /// its failure history is cleared.
    pub fn try_auth(
        &mut self,
        device: &str,
        attempt: &[u8],
        now: Instant,
    ) -> std::result::Result<(), AuthError> {
        self.prune(now);

        if self.global_failures.len() >= GLOBAL_MAX_FAILURES {
            return Err(AuthError::Locked);
        }
        if let Some(state) = self.devices.get(device)
            && state.locked_until.is_some_and(|until| now < until)
        {
            return Err(AuthError::Locked);
        }

        if constant_time_eq(attempt, &self.pin) {
            self.devices.remove(device);
            self.authorized.insert(device.to_owned(), now);
            return Ok(());
        }

        self.global_failures.push_back(now);
        let state = self.devices.entry(device.to_owned()).or_default();
        state.last_failure = Some(now);
        state.failures += 1;
        if state.failures >= MAX_DEVICE_FAILURES {
            state.failures = 0;
            state.lockouts = state.lockouts.saturating_add(1);
            state.locked_until = Some(now + lockout_duration(state.lockouts));
        }
        Err(AuthError::WrongPin)
    }

    /// Whether `device` is authorized right now. Expired entries are removed.
    pub fn is_authorized(&mut self, device: &str, now: Instant) -> bool {
        match self.authorized.get(device) {
            Some(&at) if now.saturating_duration_since(at) < AUTH_TTL => true,
            Some(_) => {
                self.authorized.remove(device);
                false
            }
            None => false,
        }
    }

    /// Removes the authorization of `device` (e.g. on disconnect).
    pub fn revoke(&mut self, device: &str) {
        self.authorized.remove(device);
    }

    fn prune(&mut self, now: Instant) {
        while self
            .global_failures
            .front()
            .is_some_and(|&t| now.saturating_duration_since(t) >= GLOBAL_WINDOW)
        {
            self.global_failures.pop_front();
        }
        self.devices.retain(|_, s| {
            let locked = s.locked_until.is_some_and(|until| now < until);
            let recent = s
                .last_failure
                .is_some_and(|t| now.saturating_duration_since(t) < DEVICE_STATE_RETENTION);
            locked || recent
        });
        self.authorized
            .retain(|_, &mut at| now.saturating_duration_since(at) < AUTH_TTL);
    }
}

/// 60 s for the first lockout, doubling each time, capped at 15 min.
fn lockout_duration(lockouts: u32) -> Duration {
    let shift = lockouts.saturating_sub(1).min(16);
    BASE_LOCKOUT.saturating_mul(1 << shift).min(MAX_LOCKOUT)
}

/// Compares without exiting early on the secret's contents. Only the secret's
/// length (not its value) can influence timing.
fn constant_time_eq(attempt: &[u8], secret: &[u8]) -> bool {
    let mut diff = u8::from(attempt.len() != secret.len());
    for (i, &s) in secret.iter().enumerate() {
        diff |= attempt.get(i).copied().unwrap_or(0) ^ s;
    }
    std::hint::black_box(diff) == 0
}
