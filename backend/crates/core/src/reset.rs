//! Resetting the Pi: reverts what the app changed, per category.
//!
//! [`ResetService::run`] runs the selected categories in a fixed order,
//! best effort (a failing category doesn't stop the others):
//!
//! 1. **routes** ([`RouteService::reset_all`]): deletes every route and
//!    always loads the empty nftables/ip state;
//! 2. **hotspots** ([`HotspotService::reset_all`]): disables and deletes
//!    every hotspot, deletes leftover `rpi-netmgr-hotspot-*` profiles and
//!    removes the firewall table;
//! 3. **vpns** ([`VpnService::reset_all`]): stops all units and deletes
//!    every config with its credentials;
//! 4. **free** ([`WifiService::reset_free`]): unfrees every stored
//!    interface (after the hotspots, because unfreeing is refused while a
//!    hotspot is on);
//! 5. **wifi** ([`WifiService::delete_app_profiles`]): deletes the Wi-Fi
//!    profiles the app created (active ones are kept with `keep_active`);
//! 6. **forwarding** ([`RouteService::reset_forwarding`]): restores the
//!    recorded original sysctls. It runs last, as its own step, and only
//!    when the routes step reported `ok` in this run (enabled routes need
//!    forwarding, so it is never restored while rules may still be
//!    loaded); otherwise it is `skipped` with a detail.
//!
//! Unselected categories are reported as `skipped`. The report always lists
//! all six categories in this order.
//!
//! This module has no HTTP or async-runtime dependency.

use std::fmt;
use std::sync::Arc;

use serde::{Deserialize, Serialize};

use crate::hotspot::HotspotService;
use crate::routing::RouteService;
use crate::vpn::VpnService;
use crate::wifi::WifiService;
use crate::{Error, Result};

/// Which categories to reset. JSON:
/// `{"routes","hotspots","vpns","free","wifi","forwarding"}`, all booleans;
/// a missing field is `false`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct ResetRequest {
    pub routes: bool,
    pub hotspots: bool,
    pub vpns: bool,
    pub free: bool,
    pub wifi: bool,
    pub forwarding: bool,
}

impl ResetRequest {
    /// Every category (used by uninstall).
    pub const fn all() -> Self {
        Self {
            routes: true,
            hotspots: true,
            vpns: true,
            free: true,
            wifi: true,
            forwarding: true,
        }
    }

    /// Whether `category` is selected.
    pub fn includes(&self, category: ResetCategory) -> bool {
        match category {
            ResetCategory::Routes => self.routes,
            ResetCategory::Hotspots => self.hotspots,
            ResetCategory::Vpns => self.vpns,
            ResetCategory::Free => self.free,
            ResetCategory::Wifi => self.wifi,
            ResetCategory::Forwarding => self.forwarding,
        }
    }

    /// Errors: [`Error::InvalidInput`] if no category is selected, or if
    /// `forwarding` is selected without `routes` (enabled routes need
    /// forwarding).
    pub fn validate(&self) -> Result<()> {
        if !ResetCategory::ALL.iter().any(|c| self.includes(*c)) {
            return Err(Error::InvalidInput(
                "select at least one category to reset".into(),
            ));
        }
        if self.forwarding && !self.routes {
            return Err(Error::InvalidInput(
                "forwarding can only be reset together with routes".into(),
            ));
        }
        Ok(())
    }
}

/// A reset category. JSON: `"routes"` | `"hotspots"` | `"vpns"` | `"free"` |
/// `"wifi"` | `"forwarding"`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ResetCategory {
    Routes,
    Hotspots,
    Vpns,
    Free,
    Wifi,
    Forwarding,
}

impl ResetCategory {
    /// Every category, in the order a reset runs them.
    pub const ALL: [Self; 6] = [
        Self::Routes,
        Self::Hotspots,
        Self::Vpns,
        Self::Free,
        Self::Wifi,
        Self::Forwarding,
    ];

    /// The JSON name.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Routes => "routes",
            Self::Hotspots => "hotspots",
            Self::Vpns => "vpns",
            Self::Free => "free",
            Self::Wifi => "wifi",
            Self::Forwarding => "forwarding",
        }
    }
}

impl fmt::Display for ResetCategory {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

/// Outcome of one category. JSON: `"ok"` | `"partial"` | `"failed"` |
/// `"skipped"`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CategoryStatus {
    /// Everything was reverted.
    Ok,
    /// Some of it was reverted; `detail` says what is left.
    Partial,
    /// Nothing could be reverted; `detail` says why.
    Failed,
    /// Not selected, or deliberately left as is (`detail` says why).
    Skipped,
}

/// One category of a [`ResetReport`]. JSON:
/// `{"category","status","detail":string|null,"removed":n}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CategoryResult {
    pub category: ResetCategory,
    pub status: CategoryStatus,
    pub detail: Option<String>,
    /// How many items (routes, hotspots/profiles, configs, interfaces,
    /// Wi-Fi profiles) were removed or reverted.
    pub removed: u32,
}

impl CategoryResult {
    /// A `skipped` result with `detail`.
    pub fn skipped(category: ResetCategory, detail: impl Into<String>) -> Self {
        Self {
            category,
            status: CategoryStatus::Skipped,
            detail: Some(detail.into()),
            removed: 0,
        }
    }
}

/// Result of [`ResetService::run`]: one entry per category, in run order.
/// JSON: `{"categories":[…]}`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResetReport {
    pub categories: Vec<CategoryResult>,
}

impl ResetReport {
    /// Whether any category `failed`.
    pub fn any_failed(&self) -> bool {
        self.categories
            .iter()
            .any(|c| c.status == CategoryStatus::Failed)
    }
}

/// Collects what a per-service reset did, then turns it into a
/// [`CategoryResult`]: no problem → `ok`; problems but something was done
/// (`progressed`) → `partial`; problems and nothing done → `failed`.
/// `detail` lists the problems, then the notes, joined by `"; "`.
#[derive(Debug, Default)]
pub(crate) struct Outcome {
    pub(crate) removed: u32,
    pub(crate) progressed: bool,
    pub(crate) problems: Vec<String>,
    pub(crate) notes: Vec<String>,
}

impl Outcome {
    /// Counts one removed item (also marks progress).
    pub(crate) fn removed_one(&mut self) {
        self.removed = self.removed.saturating_add(1);
        self.progressed = true;
    }

    pub(crate) fn problem(&mut self, message: impl Into<String>) {
        self.problems.push(message.into());
    }

    pub(crate) fn note(&mut self, message: impl Into<String>) {
        self.notes.push(message.into());
    }

    pub(crate) fn into_result(self, category: ResetCategory) -> CategoryResult {
        let status = if self.problems.is_empty() {
            CategoryStatus::Ok
        } else if self.progressed || self.removed > 0 {
            CategoryStatus::Partial
        } else {
            CategoryStatus::Failed
        };
        let parts: Vec<String> = self.problems.into_iter().chain(self.notes).collect();
        CategoryResult {
            category,
            status,
            detail: (!parts.is_empty()).then(|| parts.join("; ")),
            removed: self.removed,
        }
    }
}

/// Runs a reset over the four services (see the module docs).
pub struct ResetService {
    routes: Arc<RouteService>,
    hotspots: Arc<HotspotService>,
    vpns: Arc<VpnService>,
    wifi: Arc<WifiService>,
}

impl fmt::Debug for ResetService {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ResetService").finish_non_exhaustive()
    }
}

/// Detail of an unselected category.
const NOT_SELECTED: &str = "not selected";

impl ResetService {
    pub fn new(
        routes: Arc<RouteService>,
        hotspots: Arc<HotspotService>,
        vpns: Arc<VpnService>,
        wifi: Arc<WifiService>,
    ) -> Self {
        Self {
            routes,
            hotspots,
            vpns,
            wifi,
        }
    }

    /// Resets the categories selected in `req`, in the order of
    /// [`ResetCategory::ALL`], best effort. Calls `progress` right before
    /// each selected category runs. `keep_active_wifi` keeps Wi-Fi profiles
    /// that are active right now (the app's own connection).
    ///
    /// Doesn't validate `req` (call [`ResetRequest::validate`] first); an
    /// unselected category is `skipped`. `forwarding` is also `skipped`
    /// when the routes step of this run wasn't `ok`. No std mutex is held
    /// across an `.await`.
    pub async fn run(
        &self,
        req: &ResetRequest,
        keep_active_wifi: bool,
        progress: &(dyn Fn(ResetCategory) + Send + Sync),
    ) -> ResetReport {
        let mut categories = Vec::with_capacity(ResetCategory::ALL.len());
        let mut routes_ok = false;
        for category in ResetCategory::ALL {
            if !req.includes(category) {
                categories.push(CategoryResult::skipped(category, NOT_SELECTED));
                continue;
            }
            if category == ResetCategory::Forwarding && !routes_ok {
                categories.push(CategoryResult::skipped(
                    category,
                    "routes were not fully removed; forwarding left as is",
                ));
                continue;
            }
            progress(category);
            let result = match category {
                ResetCategory::Routes => self.routes.reset_all().await,
                ResetCategory::Hotspots => self.hotspots.reset_all().await,
                ResetCategory::Vpns => self.vpns.reset_all().await,
                ResetCategory::Free => self.wifi.reset_free().await,
                ResetCategory::Wifi => self.wifi.delete_app_profiles(keep_active_wifi).await,
                ResetCategory::Forwarding => self.routes.reset_forwarding().await,
            };
            if category == ResetCategory::Routes {
                routes_ok = result.status == CategoryStatus::Ok;
            }
            categories.push(result);
        }
        ResetReport { categories }
    }
}
