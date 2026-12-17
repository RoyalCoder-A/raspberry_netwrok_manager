//! On-disk storage of routes under `ROUTES_DIR` (mode `0700`):
//!
//! - `routes.json` (`0600`): `{"routes":[Route config, …]}` in list (rule)
//!   order, without `status`/`detail`;
//! - `routes.ip` (`0600`): the last rendered `ip -batch` file;
//! - `routes.nft` (`0600`): the last rendered nftables ruleset;
//! - `sysctl-original.json` (`0600`): the forwarding sysctls before the app
//!   first changed them (`{"ip_forward":0|1,"rp_filter":0|1|2}` or
//!   `{"unknown":true}`), written once and never overwritten; removed by a
//!   forwarding reset.
//!
//! Every file is written atomically (see [`crate::fsutil::write_atomically`]).
//! A missing `routes.json` is an empty store. An unreadable or corrupt one is
//! also empty, and [`RouteStore::load`] returns a [`LoadWarning`]; invalid or
//! duplicate entries in an otherwise valid file are dropped and reported the
//! same way.
//!
//! All methods do small, blocking `std::fs` I/O. [`super::RouteService`]
//! calls them while it holds the store lock, never across an `.await`.

use std::collections::{BTreeSet, HashSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use super::MAX_ROUTES;
use super::model::{RouteConfig, RouteSettings};
use crate::fsutil::{LoadWarning, ensure_private_dir, remove_file_if_exists, write_atomically};
use crate::{Error, Result};

/// The routes file inside the routes directory.
pub const ROUTES_FILE: &str = "routes.json";
/// The rendered `ip -batch` file inside the routes directory.
pub const IP_FILE: &str = "routes.ip";
/// The rendered nftables ruleset inside the routes directory.
pub const NFT_FILE: &str = "routes.nft";
/// The original forwarding sysctls inside the routes directory.
pub const SYSCTL_ORIGINAL_FILE: &str = "sysctl-original.json";

/// The recorded forwarding sysctls before the app first changed them, in
/// `ROUTES_DIR/sysctl-original.json`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SysctlOriginal {
    /// `{"ip_forward":0|1,"rp_filter":0|1|2}` (always in range).
    Known { ip_forward: u8, rp_filter: u8 },
    /// `{"unknown":true}`: they were already `1`/`2`, so it is not known
    /// whether the app or something else set them.
    Unknown,
}

impl SysctlOriginal {
    /// `Known` when both values are in range (`ip_forward` 0–1,
    /// `rp_filter` 0–2), else `None`.
    pub fn known(ip_forward: u8, rp_filter: u8) -> Option<Self> {
        (ip_forward <= 1 && rp_filter <= 2).then_some(Self::Known {
            ip_forward,
            rp_filter,
        })
    }
}

#[derive(Default, Serialize, Deserialize)]
struct SysctlFile {
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    unknown: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    ip_forward: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    rp_filter: Option<u8>,
}

impl From<SysctlOriginal> for SysctlFile {
    fn from(o: SysctlOriginal) -> Self {
        match o {
            SysctlOriginal::Known {
                ip_forward,
                rp_filter,
            } => Self {
                unknown: false,
                ip_forward: Some(ip_forward),
                rp_filter: Some(rp_filter),
            },
            SysctlOriginal::Unknown => Self {
                unknown: true,
                ..Self::default()
            },
        }
    }
}

impl TryFrom<SysctlFile> for SysctlOriginal {
    type Error = ();

    fn try_from(f: SysctlFile) -> std::result::Result<Self, ()> {
        match f {
            SysctlFile {
                unknown: true,
                ip_forward: None,
                rp_filter: None,
            } => Ok(Self::Unknown),
            SysctlFile {
                unknown: false,
                ip_forward: Some(a),
                rp_filter: Some(b),
            } => Self::known(a, b).ok_or(()),
            _ => Err(()),
        }
    }
}

#[derive(Default, Serialize, Deserialize)]
struct FileFormat {
    routes: Vec<serde_json::Value>,
}

#[derive(Serialize)]
struct FileFormatOut<'a> {
    routes: &'a [RouteConfig],
}

/// Which rendered file to write.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Rendered {
    Ip,
    Nft,
}

/// The ordered route list, mirrored to `routes.json`.
///
/// The in-memory list only changes after the file was written successfully.
/// Not internally synchronized: the service keeps it behind a `Mutex`.
#[derive(Debug)]
pub struct RouteStore {
    dir: PathBuf,
    routes: Vec<RouteConfig>,
    /// Content last written by this process to `routes.ip` / `routes.nft`
    /// (`None`: nothing written yet, or the last write failed).
    ip_written: Option<String>,
    nft_written: Option<String>,
}

impl RouteStore {
    /// Loads `dir/routes.json`. Never fails: a missing file yields an empty
    /// store without a warning; an unreadable or corrupt file yields an empty
    /// store plus a [`LoadWarning`]; invalid entries (failing the request
    /// validation rules, id outside 1–32, duplicate id or name) and entries
    /// beyond 32 are dropped with a warning. Nothing is written.
    pub fn load(dir: impl Into<PathBuf>) -> (Self, Option<LoadWarning>) {
        let dir = dir.into();
        let path = dir.join(ROUTES_FILE);
        let (routes, warning) = match fs::read_to_string(&path) {
            Ok(content) => parse(&content),
            Err(e) if e.kind() == io::ErrorKind::NotFound => (Vec::new(), None),
            Err(e) => (
                Vec::new(),
                Some(format!("could not read file ({e}); treating as empty")),
            ),
        };
        let warning = warning.map(|w| LoadWarning::new(format!("{}: {w}", path.display())));
        (
            Self {
                dir,
                routes,
                ip_written: None,
                nft_written: None,
            },
            warning,
        )
    }

    /// The routes directory.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// Number of stored routes.
    pub fn len(&self) -> usize {
        self.routes.len()
    }

    /// Whether no route is stored.
    pub fn is_empty(&self) -> bool {
        self.routes.is_empty()
    }

    /// Path of `routes.json`.
    pub fn routes_path(&self) -> PathBuf {
        self.dir.join(ROUTES_FILE)
    }

    /// Path of `routes.ip`.
    pub fn ip_path(&self) -> PathBuf {
        self.dir.join(IP_FILE)
    }

    /// Path of `routes.nft`.
    pub fn nft_path(&self) -> PathBuf {
        self.dir.join(NFT_FILE)
    }

    /// All routes in list order.
    pub fn routes(&self) -> Vec<RouteConfig> {
        self.routes.clone()
    }

    /// The route with `id`, else [`Error::NotFound`].
    pub fn get(&self, id: u8) -> Result<&RouteConfig> {
        self.routes
            .iter()
            .find(|r| r.id == id)
            .ok_or_else(|| Error::NotFound(format!("route {id}")))
    }

    /// Appends a new route under the lowest free id.
    ///
    /// Errors: [`Error::Conflict`] (duplicate name, or 32 routes stored),
    /// [`Error::Command`] (write failed; the store is unchanged).
    pub(crate) fn create(&mut self, settings: RouteSettings) -> Result<RouteConfig> {
        self.check_name_free(&settings.name, None)?;
        let used: BTreeSet<u8> = self.routes.iter().map(|r| r.id).collect();
        let id = (1..=MAX_ROUTES)
            .find(|id| !used.contains(id))
            .ok_or_else(|| Error::Conflict(format!("at most {MAX_ROUTES} routes can be stored")))?;
        let route = RouteConfig { id, settings };
        let mut next = self.routes.clone();
        next.push(route.clone());
        self.persist(next)?;
        Ok(route)
    }

    /// Replaces the settings of route `id`, keeping its position.
    ///
    /// Errors: [`Error::NotFound`], [`Error::Conflict`] (duplicate name),
    /// [`Error::Command`].
    pub(crate) fn replace(&mut self, id: u8, settings: RouteSettings) -> Result<RouteConfig> {
        let pos = self.position(id)?;
        self.check_name_free(&settings.name, Some(id))?;
        let route = RouteConfig { id, settings };
        if self.routes[pos] == route {
            return Ok(route);
        }
        let mut next = self.routes.clone();
        next[pos] = route.clone();
        self.persist(next)?;
        Ok(route)
    }

    /// Sets `enabled` of route `id` (no write if unchanged).
    ///
    /// Errors: [`Error::NotFound`], [`Error::Command`].
    pub(crate) fn set_enabled(&mut self, id: u8, enabled: bool) -> Result<RouteConfig> {
        let pos = self.position(id)?;
        let mut route = self.routes[pos].clone();
        if route.settings.enabled == enabled {
            return Ok(route);
        }
        route.settings.enabled = enabled;
        let mut next = self.routes.clone();
        next[pos] = route.clone();
        self.persist(next)?;
        Ok(route)
    }

    /// Removes route `id`.
    ///
    /// Errors: [`Error::NotFound`], [`Error::Command`].
    pub(crate) fn remove(&mut self, id: u8) -> Result<()> {
        let pos = self.position(id)?;
        let mut next = self.routes.clone();
        next.remove(pos);
        self.persist(next)
    }

    /// Reorders the list to `ids`, which must be a permutation of all ids.
    ///
    /// Errors: [`Error::InvalidInput`] (not a permutation), [`Error::Command`].
    pub(crate) fn reorder(&mut self, ids: &[u8]) -> Result<Vec<RouteConfig>> {
        let current: HashSet<u8> = self.routes.iter().map(|r| r.id).collect();
        let given: HashSet<u8> = ids.iter().copied().collect();
        if ids.len() != self.routes.len() || given.len() != ids.len() || given != current {
            return Err(Error::InvalidInput(
                "ids must list every route id exactly once".into(),
            ));
        }
        let next: Vec<RouteConfig> = ids
            .iter()
            .filter_map(|id| self.routes.iter().find(|r| r.id == *id).cloned())
            .collect();
        if next != self.routes {
            self.persist(next)?;
        }
        Ok(self.routes.clone())
    }

    /// Removes every route. Returns how many were stored (no write if none).
    ///
    /// Errors: [`Error::Command`] (write failed; the store is unchanged).
    pub(crate) fn clear(&mut self) -> Result<usize> {
        let n = self.routes.len();
        if n > 0 {
            self.persist(Vec::new())?;
        }
        Ok(n)
    }

    /// Path of `sysctl-original.json`.
    pub fn sysctl_original_path(&self) -> PathBuf {
        self.dir.join(SYSCTL_ORIGINAL_FILE)
    }

    /// Whether `sysctl-original.json` exists (a symlink or other entry at
    /// that path counts too, so it is never overwritten).
    pub(crate) fn has_sysctl_original(&self) -> bool {
        fs::symlink_metadata(self.sysctl_original_path()).is_ok()
    }

    /// Writes `sysctl-original.json` atomically (`0600`) unless it already
    /// exists. Returns whether it was written.
    ///
    /// Errors: [`Error::Command`] (write failed).
    pub(crate) fn record_sysctl_original(&mut self, original: SysctlOriginal) -> Result<bool> {
        if self.has_sysctl_original() {
            return Ok(false);
        }
        let json = serde_json::to_vec(&SysctlFile::from(original))
            .map_err(|e| Error::Command(format!("could not encode the sysctl values: {e}")))?;
        ensure_private_dir(&self.dir)
            .and_then(|()| write_atomically(&self.sysctl_original_path(), &json))
            .map_err(|e| {
                Error::Command(format!("could not save the original sysctl values: {e}"))
            })?;
        Ok(true)
    }

    /// Reads `sysctl-original.json`: `Ok(None)` if it doesn't exist.
    ///
    /// Errors: [`Error::Command`] (unreadable), [`Error::InvalidInput`]
    /// (corrupt, or values out of range).
    pub(crate) fn read_sysctl_original(&self) -> Result<Option<SysctlOriginal>> {
        let path = self.sysctl_original_path();
        let content = match fs::read(&path) {
            Ok(c) => c,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(e) => {
                return Err(Error::Command(format!(
                    "could not read {}: {e}",
                    path.display()
                )));
            }
        };
        let corrupt = || Error::InvalidInput(format!("{} is corrupt", path.display()));
        let file: SysctlFile = serde_json::from_slice(&content).map_err(|_| corrupt())?;
        SysctlOriginal::try_from(file)
            .map(Some)
            .map_err(|()| corrupt())
    }

    /// Removes `sysctl-original.json` (a missing file is not an error).
    ///
    /// Errors: [`Error::Command`].
    pub(crate) fn remove_sysctl_original(&mut self) -> Result<()> {
        let path = self.sysctl_original_path();
        remove_file_if_exists(&path)
            .map_err(|e| Error::Command(format!("could not remove {}: {e}", path.display())))
    }

    /// Writes `content` to `routes.ip` or `routes.nft` atomically (`0600`)
    /// and returns its path. Skips the write when this process last wrote
    /// exactly `content` and the file still exists.
    ///
    /// Errors: [`Error::Command`] (the cache is cleared, so the next call
    /// writes again).
    pub(crate) fn write_rendered(&mut self, which: Rendered, content: &str) -> Result<PathBuf> {
        let (path, cache) = match which {
            Rendered::Ip => (self.ip_path(), &mut self.ip_written),
            Rendered::Nft => (self.nft_path(), &mut self.nft_written),
        };
        if cache.as_deref() == Some(content) && path.is_file() {
            return Ok(path);
        }
        *cache = None;
        ensure_private_dir(&self.dir)
            .and_then(|()| write_atomically(&path, content.as_bytes()))
            .map_err(|e| Error::Command(format!("could not write {}: {e}", path.display())))?;
        *cache = Some(content.to_owned());
        Ok(path)
    }

    fn position(&self, id: u8) -> Result<usize> {
        self.routes
            .iter()
            .position(|r| r.id == id)
            .ok_or_else(|| Error::NotFound(format!("route {id}")))
    }

    /// [`Error::Conflict`] if another route (not `except`) already has
    /// `name` (case-insensitive).
    fn check_name_free(&self, name: &str, except: Option<u8>) -> Result<()> {
        let lower = name.to_lowercase();
        if self
            .routes
            .iter()
            .any(|r| Some(r.id) != except && r.settings.name.to_lowercase() == lower)
        {
            return Err(Error::Conflict(format!(
                "a route named \"{name}\" already exists"
            )));
        }
        Ok(())
    }

    fn persist(&mut self, next: Vec<RouteConfig>) -> Result<()> {
        let json = serde_json::to_vec(&FileFormatOut { routes: &next })
            .map_err(|e| Error::Command(format!("could not encode the routes: {e}")))?;
        ensure_private_dir(&self.dir)
            .and_then(|()| write_atomically(&self.routes_path(), &json))
            .map_err(|e| Error::Command(format!("could not save the routes: {e}")))?;
        self.routes = next;
        Ok(())
    }
}

/// Parses the file, keeping only valid routes with unique ids and names
/// (first wins), at most [`MAX_ROUTES`].
fn parse(content: &str) -> (Vec<RouteConfig>, Option<String>) {
    let file: FileFormat = match serde_json::from_str(content) {
        Ok(file) => file,
        Err(e) => {
            return (
                Vec::new(),
                Some(format!("corrupt file ({e}); treating as empty")),
            );
        }
    };
    let total = file.routes.len();
    let mut routes: Vec<RouteConfig> = Vec::new();
    let mut ids = HashSet::new();
    let mut names = HashSet::new();
    for value in file.routes {
        let Ok(route) = serde_json::from_value::<RouteConfig>(value) else {
            continue;
        };
        let valid = (1..=MAX_ROUTES).contains(&route.id)
            && routes.len() < usize::from(MAX_ROUTES)
            && route.settings.check().is_ok()
            && !ids.contains(&route.id)
            && !names.contains(&route.settings.name.to_lowercase());
        if valid {
            ids.insert(route.id);
            names.insert(route.settings.name.to_lowercase());
            routes.push(route);
        }
    }
    let dropped = total - routes.len();
    let warning = (dropped > 0).then(|| format!("ignored {dropped} invalid or duplicate route(s)"));
    (routes, warning)
}
