use std::{
    net::SocketAddr,
    sync::{Arc, Mutex, MutexGuard},
    time::{SystemTime, UNIX_EPOCH},
};

use rpi_netmgr_core::{
    hotspot::HotspotService,
    reset::{
        CategoryResult, CategoryStatus, ResetCategory, ResetReport, ResetRequest, ResetService,
    },
    routing::RouteService,
    token::ApiToken,
    vpn::VpnService,
    wifi::WifiService,
};
use serde::Serialize;

/// Shared application state, cloned into every handler.
///
/// Keep it cheap to clone: wrap heavy members in `Arc`.
#[derive(Debug, Clone)]
pub struct AppState {
    /// Wi-Fi management (per-interface operations live inside).
    pub wifi: Arc<WifiService>,
    /// OpenVPN config management (per-config operations live inside).
    pub vpn: Arc<VpnService>,
    /// Hotspot management (shares `wifi`'s per-interface exclusion).
    pub hotspot: Arc<HotspotService>,
    /// Policy routes (reads the hotspot and VPN services live).
    pub routes: Arc<RouteService>,
    /// Resets the four services above (`POST /reset`).
    pub reset: Arc<ResetService>,
    /// The state of the last/current reset job; also drives the reset gate.
    pub reset_job: Arc<ResetJob>,
    /// Drains change requests before a reset: the reset gate holds a read
    /// guard (taken with `try_read`) for the whole mutating request, the
    /// reset task takes the write guard around `ResetService::run`. Never
    /// taken by reads (e.g. `GET /reset`).
    pub reset_lock: Arc<tokio::sync::RwLock<()>>,
    /// The API bearer token. `Debug` is redacted.
    pub token: Arc<ApiToken>,
    /// The HTTP listen address; its port is reported by `GET /network`.
    pub bind_addr: SocketAddr,
    /// Preferred interface for the reported primary IP (`BLE_IFACE`).
    pub ble_iface: Option<String>,
}

/// Phase of the reset job. JSON: `"idle"` | `"running"` | `"done"`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum JobPhase {
    /// No reset since the server started.
    Idle,
    Running,
    /// The last reset finished; its report stays until the next one.
    Done,
}

/// `GET`/`POST /reset` payload (`{"reset": ResetState}`). Timestamps are
/// RFC 3339 UTC (`YYYY-MM-DDTHH:MM:SSZ`) or `null`.
#[derive(Debug, Clone, Serialize)]
pub struct ResetState {
    pub state: JobPhase,
    /// The category running now (`null` when not running or between steps).
    pub step: Option<ResetCategory>,
    pub request: Option<ResetRequest>,
    pub report: Option<ResetReport>,
    pub started_at: Option<String>,
    pub finished_at: Option<String>,
}

impl ResetState {
    const fn idle() -> Self {
        Self {
            state: JobPhase::Idle,
            step: None,
            request: None,
            report: None,
            started_at: None,
            finished_at: None,
        }
    }
}

/// The single reset job of this process. The state sits behind a std mutex
/// that is only held for short, synchronous updates (never across an
/// `.await`).
#[derive(Debug)]
pub struct ResetJob {
    state: Mutex<ResetState>,
}

impl Default for ResetJob {
    fn default() -> Self {
        Self {
            state: Mutex::new(ResetState::idle()),
        }
    }
}

impl ResetJob {
    fn lock(&self) -> MutexGuard<'_, ResetState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// A copy of the current state.
    pub fn snapshot(&self) -> ResetState {
        self.lock().clone()
    }

    /// Whether a reset is running (the reset gate).
    pub fn is_running(&self) -> bool {
        self.lock().state == JobPhase::Running
    }

    /// Atomically switches to `running` for `req` (clearing the last
    /// report) and returns the new state, or `None` if a reset is already
    /// running.
    pub fn try_start(&self, req: ResetRequest) -> Option<ResetState> {
        let mut state = self.lock();
        if state.state == JobPhase::Running {
            return None;
        }
        *state = ResetState {
            state: JobPhase::Running,
            step: None,
            request: Some(req),
            report: None,
            started_at: Some(now_rfc3339()),
            finished_at: None,
        };
        Some(state.clone())
    }

    /// Records the category that is about to run.
    pub fn set_step(&self, category: ResetCategory) {
        let mut state = self.lock();
        if state.state == JobPhase::Running {
            state.step = Some(category);
        }
    }

    /// Switches to `done` with `report`.
    pub fn finish(&self, report: ResetReport) {
        let mut state = self.lock();
        state.state = JobPhase::Done;
        state.step = None;
        state.report = Some(report);
        state.finished_at = Some(now_rfc3339());
    }
}

/// Report used when the reset task itself died (panicked): every selected
/// category is `failed`, the others `skipped`.
pub fn aborted_report(req: &ResetRequest) -> ResetReport {
    ResetReport {
        categories: ResetCategory::ALL
            .iter()
            .map(|&category| {
                if req.includes(category) {
                    CategoryResult {
                        category,
                        status: CategoryStatus::Failed,
                        detail: Some("the reset stopped unexpectedly".into()),
                        removed: 0,
                    }
                } else {
                    CategoryResult::skipped(category, "not selected")
                }
            })
            .collect(),
    }
}

/// The current time as RFC 3339 UTC with second precision.
pub fn now_rfc3339() -> String {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    rfc3339_utc(secs)
}

/// Formats seconds since the Unix epoch as `YYYY-MM-DDTHH:MM:SSZ`
/// (proleptic Gregorian calendar; Howard Hinnant's `civil_from_days`).
fn rfc3339_utc(secs: u64) -> String {
    let days = i64::try_from(secs / 86_400).unwrap_or(i64::MAX / 2);
    let rem = secs % 86_400;
    let (hour, minute, second) = (rem / 3600, (rem % 3600) / 60, rem % 60);

    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);

    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}Z")
}
