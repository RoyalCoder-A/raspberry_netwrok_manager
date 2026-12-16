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

#[cfg(test)]
mod tests {
    use super::*;

    const PIN: &str = "123456";

    fn guard() -> PinGuard {
        PinGuard::new(PIN).unwrap()
    }

    fn fail_n(g: &mut PinGuard, dev: &str, n: u32, now: Instant) {
        for _ in 0..n {
            assert_eq!(g.try_auth(dev, b"000000", now), Err(AuthError::WrongPin));
        }
    }

    #[test]
    fn invalid_pin_config_rejected() {
        for bad in [
            "",
            "12345",
            "12345a",
            "１２３４５６",
            "12345678901234567",
            " 123456",
        ] {
            assert!(
                matches!(PinGuard::new(bad), Err(Error::InvalidInput(_))),
                "{bad:?}"
            );
        }
        assert!(PinGuard::new("123456").is_ok());
        assert!(PinGuard::new("1234567890123456").is_ok());
    }

    #[test]
    fn invalid_pin_error_does_not_leak_pin() {
        let err = PinGuard::new("98765x").unwrap_err().to_string();
        assert!(!err.contains("98765"));
    }

    #[test]
    fn debug_redacts_pin() {
        assert!(!format!("{:?}", guard()).contains(PIN));
    }

    #[test]
    fn correct_pin_authorizes() {
        let mut g = guard();
        let now = Instant::now();
        assert!(!g.is_authorized("a", now));
        assert_eq!(g.try_auth("a", PIN.as_bytes(), now), Ok(()));
        assert!(g.is_authorized("a", now));
        assert!(!g.is_authorized("b", now));
    }

    #[test]
    fn wrong_pin_rejected() {
        let mut g = guard();
        let now = Instant::now();
        for bad in [&b"123457"[..], b"12345", b"1234567", b"", b"123456\n"] {
            assert_eq!(g.try_auth("a", bad, now), Err(AuthError::WrongPin));
            g = guard();
        }
        assert!(!g.is_authorized("a", now));
    }

    #[test]
    fn constant_time_eq_cases() {
        assert!(constant_time_eq(b"123456", b"123456"));
        assert!(!constant_time_eq(b"123450", b"123456"));
        assert!(!constant_time_eq(b"12345", b"123456"));
        assert!(!constant_time_eq(b"1234560", b"123456"));
        assert!(!constant_time_eq(b"", b"123456"));
    }

    #[test]
    fn lockout_after_five_failures_rejects_correct_pin() {
        let mut g = guard();
        let t0 = Instant::now();
        fail_n(&mut g, "a", 4, t0);
        // Still unlocked after 4.
        assert_eq!(g.try_auth("a", b"000000", t0), Err(AuthError::WrongPin));
        // 5th failure locks; correct PIN now rejected as Locked.
        assert_eq!(g.try_auth("a", PIN.as_bytes(), t0), Err(AuthError::Locked));
        assert_eq!(
            g.try_auth("a", PIN.as_bytes(), t0 + Duration::from_secs(59)),
            Err(AuthError::Locked)
        );
        assert!(!g.is_authorized("a", t0));
        // Other devices unaffected.
        assert_eq!(g.try_auth("b", PIN.as_bytes(), t0), Ok(()));
        // After 60 s the device can try again.
        assert_eq!(
            g.try_auth("a", PIN.as_bytes(), t0 + Duration::from_secs(60)),
            Ok(())
        );
    }

    #[test]
    fn lockout_backoff_doubles_up_to_cap() {
        let mut g = guard();
        let mut now = Instant::now();
        let expected = [60u64, 120, 240, 480, 900, 900];
        for secs in expected {
            // Keep the global window clear between rounds.
            now += GLOBAL_WINDOW;
            fail_n(&mut g, "a", MAX_DEVICE_FAILURES, now);
            let just_before = now + Duration::from_secs(secs - 1);
            assert_eq!(
                g.try_auth("a", b"000000", just_before),
                Err(AuthError::Locked),
                "lockout {secs}s"
            );
            now += Duration::from_secs(secs);
            // Unlocked exactly at expiry (failure count was reset at lock).
            assert!(g.devices["a"].locked_until.unwrap() <= now);
        }
        assert_eq!(lockout_duration(u32::MAX), MAX_LOCKOUT);
    }

    #[test]
    fn success_resets_failures_and_backoff() {
        let mut g = guard();
        let t0 = Instant::now();
        fail_n(&mut g, "a", 4, t0);
        assert_eq!(g.try_auth("a", PIN.as_bytes(), t0), Ok(()));
        // Needs 5 fresh failures to lock again.
        fail_n(&mut g, "a", 4, t0);
        assert_eq!(g.try_auth("a", PIN.as_bytes(), t0), Ok(()));
        assert!(!g.devices.contains_key("a"));
    }

    #[test]
    fn global_limit_across_devices() {
        let mut g = guard();
        let t0 = Instant::now();
        for i in 0..GLOBAL_MAX_FAILURES {
            assert_eq!(
                g.try_auth(&format!("dev{i}"), b"000000", t0),
                Err(AuthError::WrongPin)
            );
        }
        // A fresh device with the correct PIN is now rejected.
        assert_eq!(
            g.try_auth("fresh", PIN.as_bytes(), t0),
            Err(AuthError::Locked)
        );
        assert_eq!(
            g.try_auth(
                "fresh",
                PIN.as_bytes(),
                t0 + GLOBAL_WINDOW - Duration::from_secs(1)
            ),
            Err(AuthError::Locked)
        );
        // Window clears after 5 min.
        assert_eq!(
            g.try_auth("fresh", PIN.as_bytes(), t0 + GLOBAL_WINDOW),
            Ok(())
        );
    }

    #[test]
    fn global_window_is_rolling() {
        let mut g = guard();
        let t0 = Instant::now();
        for i in 0..10 {
            let _ = g.try_auth(&format!("x{i}"), b"0", t0);
        }
        let t1 = t0 + Duration::from_secs(120);
        for i in 0..10 {
            let _ = g.try_auth(&format!("y{i}"), b"0", t1);
        }
        assert_eq!(g.try_auth("z", PIN.as_bytes(), t1), Err(AuthError::Locked));
        // First 10 expire at t0+5min; the second 10 still count.
        let t2 = t0 + GLOBAL_WINDOW;
        assert_eq!(g.global_failures.len(), 20);
        assert_eq!(g.try_auth("z", PIN.as_bytes(), t2), Ok(()));
        assert_eq!(g.global_failures.len(), 10);
    }

    #[test]
    fn ttl_expiry() {
        let mut g = guard();
        let t0 = Instant::now();
        g.try_auth("a", PIN.as_bytes(), t0).unwrap();
        assert!(g.is_authorized("a", t0 + AUTH_TTL - Duration::from_secs(1)));
        assert!(!g.is_authorized("a", t0 + AUTH_TTL));
        assert!(!g.authorized.contains_key("a"));
    }

    #[test]
    fn revoke_works() {
        let mut g = guard();
        let now = Instant::now();
        g.try_auth("a", PIN.as_bytes(), now).unwrap();
        g.try_auth("b", PIN.as_bytes(), now).unwrap();
        g.revoke("a");
        g.revoke("unknown");
        assert!(!g.is_authorized("a", now));
        assert!(g.is_authorized("b", now));
    }

    #[test]
    fn memory_is_bounded_under_address_flood() {
        let mut g = guard();
        let mut now = Instant::now();
        // Many random addresses over a long time.
        for i in 0..10_000u32 {
            let _ = g.try_auth(&format!("rand{i}"), b"000000", now);
            now += Duration::from_secs(1);
        }
        // Only counted failures create entries: ≤ 20 per 5 min, kept ≤ 1 h.
        let bound = GLOBAL_MAX_FAILURES
            * (DEVICE_STATE_RETENTION.as_secs() / GLOBAL_WINDOW.as_secs() + 1) as usize;
        assert!(g.devices.len() <= bound, "{}", g.devices.len());
        assert!(g.global_failures.len() <= GLOBAL_MAX_FAILURES);
    }

    #[test]
    fn stale_device_state_is_pruned() {
        let mut g = guard();
        let t0 = Instant::now();
        fail_n(&mut g, "a", 2, t0);
        g.prune(t0 + DEVICE_STATE_RETENTION);
        assert!(!g.devices.contains_key("a"));
    }
}
