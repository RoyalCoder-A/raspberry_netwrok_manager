//! On-disk storage of hotspot configs under `HOTSPOT_DIR` (mode `0700`):
//!
//! - `config.json` (`0600`):
//!   `{"hotspots":[{"iface","ssid","password","band","hidden","enabled",
//!   "subnet","blocked":["aa:bb:…"]}]}`. It holds the hotspot passwords,
//!   hence the file mode.
//! - `firewall.nft` (`0600`): the last rendered ruleset (see
//!   [`super::render_firewall`]).
//!
//! Every file is written atomically (see [`crate::fsutil::write_atomically`]).
//! A missing `config.json` is an empty store. An unreadable or corrupt one is
//! also empty, and [`HotspotStore::load`] returns a [`LoadWarning`]; invalid
//! entries in an otherwise valid file are dropped and reported the same way.
//!
//! All methods do small, blocking `std::fs` I/O. [`super::HotspotService`]
//! calls them while it holds the store lock, never across an `.await`.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use super::{Band, HotspotSettings, MAX_BLOCKED, MacAddr, SUBNET_MAX, SUBNET_MIN};
use crate::fsutil::{LoadWarning, write_atomically};
use crate::wifi::{Password, validate_iface_name, validate_ssid};
use crate::{Error, Result};

/// The config file inside the hotspot directory.
pub const CONFIG_FILE: &str = "config.json";
/// The rendered nftables ruleset inside the hotspot directory.
pub const FIREWALL_FILE: &str = "firewall.nft";

/// The stored hotspot of one interface. `Debug` redacts the password (via
/// [`Password`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HotspotConfig {
    /// Validated interface name.
    pub iface: String,
    pub settings: HotspotSettings,
    /// Desired state: the hotspot runs (and is restored at startup).
    pub enabled: bool,
    /// Subnet index `k` (1–254): subnet `10.42.k.0/24`, gateway `10.42.k.1`.
    pub subnet: u8,
    /// Blocked client MACs (at most [`MAX_BLOCKED`]).
    pub blocked: BTreeSet<MacAddr>,
}

/// On-disk entry. Deliberately no `Debug`: it holds the plain password.
#[derive(Serialize, Deserialize)]
struct FileEntry {
    iface: String,
    ssid: String,
    password: String,
    band: Band,
    hidden: bool,
    enabled: bool,
    subnet: u8,
    #[serde(default)]
    blocked: Vec<String>,
}

#[derive(Default, Serialize, Deserialize)]
struct FileFormat {
    hotspots: Vec<FileEntry>,
}

/// Hotspot configs per interface, mirrored to `config.json`.
///
/// The in-memory map only changes after the file was written successfully,
/// so memory and disk never disagree. Not internally synchronized: the
/// service keeps it behind a `Mutex`.
#[derive(Debug)]
pub struct HotspotStore {
    dir: PathBuf,
    entries: BTreeMap<String, HotspotConfig>,
    /// The ruleset last written successfully to `firewall.nft` by this
    /// process (`None`: nothing written yet, or the last write failed).
    /// Lets [`Self::write_firewall`] skip rewriting an unchanged file.
    firewall_written: Option<String>,
}

impl HotspotStore {
    /// Loads `dir/config.json`. Never fails: a missing file yields an empty
    /// store without a warning; an unreadable or corrupt file yields an empty
    /// store plus a [`LoadWarning`]; invalid entries (bad name, SSID,
    /// password or subnet, duplicate interface or subnet) and invalid or
    /// excess blocked MACs are dropped with a warning. Nothing is written.
    pub fn load(dir: impl Into<PathBuf>) -> (Self, Option<LoadWarning>) {
        let dir = dir.into();
        let path = dir.join(CONFIG_FILE);
        let (entries, warning) = match fs::read_to_string(&path) {
            Ok(content) => parse(&content),
            Err(e) if e.kind() == io::ErrorKind::NotFound => (BTreeMap::new(), None),
            Err(e) => (
                BTreeMap::new(),
                Some(format!("could not read file ({e}); treating as empty")),
            ),
        };
        let warning = warning.map(|w| LoadWarning::new(format!("{}: {w}", path.display())));
        (
            Self {
                dir,
                entries,
                firewall_written: None,
            },
            warning,
        )
    }

    /// The hotspot directory.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// Path of `config.json`.
    pub fn config_path(&self) -> PathBuf {
        self.dir.join(CONFIG_FILE)
    }

    /// Path of `firewall.nft`.
    pub fn firewall_path(&self) -> PathBuf {
        self.dir.join(FIREWALL_FILE)
    }

    /// The config of `iface`, if any.
    pub fn get(&self, iface: &str) -> Option<&HotspotConfig> {
        self.entries.get(iface)
    }

    /// All configs, sorted by interface name.
    pub fn configs(&self) -> Vec<HotspotConfig> {
        self.entries.values().cloned().collect()
    }

    /// Names of the interfaces with `enabled` set, sorted.
    pub fn enabled_ifaces(&self) -> BTreeSet<String> {
        self.entries
            .values()
            .filter(|c| c.enabled)
            .map(|c| c.iface.clone())
            .collect()
    }

    /// Blocked MACs of every config.
    pub fn blocked(&self) -> BTreeMap<String, BTreeSet<MacAddr>> {
        self.entries
            .values()
            .map(|c| (c.iface.clone(), c.blocked.clone()))
            .collect()
    }

    /// Creates or replaces the settings of `iface`. A new config is
    /// disabled, has no blocked MACs and gets the lowest unused subnet
    /// index; an existing one keeps `enabled`, `subnet` and `blocked`.
    ///
    /// Errors: [`Error::InvalidInput`] for an invalid name,
    /// [`Error::Conflict`] when all subnet indexes are taken,
    /// [`Error::Command`] if the write fails (the store is then unchanged).
    pub(crate) fn upsert(
        &mut self,
        iface: &str,
        settings: HotspotSettings,
    ) -> Result<HotspotConfig> {
        validate_iface_name(iface)?;
        let config = match self.entries.get(iface) {
            Some(current) => HotspotConfig {
                settings,
                ..current.clone()
            },
            None => HotspotConfig {
                iface: iface.to_owned(),
                settings,
                enabled: false,
                subnet: self
                    .next_subnet()
                    .ok_or_else(|| Error::Conflict("no free hotspot subnet is left".into()))?,
                blocked: BTreeSet::new(),
            },
        };
        self.put(config)
    }

    /// Sets `enabled` of `iface` and persists (no write if unchanged).
    ///
    /// Errors: [`Error::NotFound`], [`Error::Command`] (write failed).
    pub(crate) fn set_enabled(&mut self, iface: &str, enabled: bool) -> Result<HotspotConfig> {
        let mut config = self.require(iface)?.clone();
        if config.enabled == enabled {
            return Ok(config);
        }
        config.enabled = enabled;
        self.put(config)
    }

    /// Adds (`block`) or removes `mac` from the blocked set of `iface` and
    /// persists (no write if unchanged).
    ///
    /// Errors: [`Error::NotFound`], [`Error::Conflict`] when
    /// [`MAX_BLOCKED`] MACs are already blocked, [`Error::Command`].
    pub(crate) fn set_blocked(
        &mut self,
        iface: &str,
        mac: MacAddr,
        block: bool,
    ) -> Result<HotspotConfig> {
        let mut config = self.require(iface)?.clone();
        if config.blocked.contains(&mac) == block {
            return Ok(config);
        }
        if block {
            if config.blocked.len() >= MAX_BLOCKED {
                return Err(Error::Conflict(format!(
                    "at most {MAX_BLOCKED} clients can be blocked"
                )));
            }
            config.blocked.insert(mac);
        } else {
            config.blocked.remove(&mac);
        }
        self.put(config)
    }

    /// Removes the config of `iface` and persists. Returns `Ok(false)`
    /// (without writing) if there was none.
    ///
    /// Errors: [`Error::Command`] (write failed; the store is unchanged).
    pub(crate) fn remove(&mut self, iface: &str) -> Result<bool> {
        if !self.entries.contains_key(iface) {
            return Ok(false);
        }
        let mut next = self.entries.clone();
        next.remove(iface);
        self.persist(next)?;
        Ok(true)
    }

    /// Writes `content` to `firewall.nft` atomically (`0600`) and returns
    /// its path. Skips the write (and its `fsync`) when this process last
    /// wrote exactly `content` and the file still exists, so the periodic
    /// reconcile doesn't rewrite an unchanged file.
    ///
    /// Errors: [`Error::Command`] if the write fails (the cache is cleared,
    /// so the next call writes again).
    pub(crate) fn write_firewall(&mut self, content: &str) -> Result<PathBuf> {
        let path = self.firewall_path();
        if self.firewall_written.as_deref() == Some(content) && path.is_file() {
            return Ok(path);
        }
        self.firewall_written = None;
        write_atomically(&path, content.as_bytes())
            .map_err(|e| Error::Command(format!("could not write the hotspot firewall: {e}")))?;
        self.firewall_written = Some(content.to_owned());
        Ok(path)
    }

    fn require(&self, iface: &str) -> Result<&HotspotConfig> {
        self.entries
            .get(iface)
            .ok_or_else(|| Error::NotFound(format!("hotspot on {iface}")))
    }

    /// Lowest subnet index in `SUBNET_MIN..=SUBNET_MAX` not used by a config.
    fn next_subnet(&self) -> Option<u8> {
        let used: BTreeSet<u8> = self.entries.values().map(|c| c.subnet).collect();
        (SUBNET_MIN..=SUBNET_MAX).find(|k| !used.contains(k))
    }

    fn put(&mut self, config: HotspotConfig) -> Result<HotspotConfig> {
        let mut next = self.entries.clone();
        next.insert(config.iface.clone(), config.clone());
        self.persist(next)?;
        Ok(config)
    }

    fn persist(&mut self, next: BTreeMap<String, HotspotConfig>) -> Result<()> {
        let file = FileFormat {
            hotspots: next.values().map(to_file).collect(),
        };
        let json = serde_json::to_vec(&file)
            .map_err(|e| Error::Command(format!("could not encode the hotspot config: {e}")))?;
        write_atomically(&self.config_path(), &json)
            .map_err(|e| Error::Command(format!("could not save the hotspot config: {e}")))?;
        self.entries = next;
        Ok(())
    }
}

fn to_file(c: &HotspotConfig) -> FileEntry {
    FileEntry {
        iface: c.iface.clone(),
        ssid: c.settings.ssid().to_owned(),
        password: c.settings.password().expose().to_owned(),
        band: c.settings.band(),
        hidden: c.settings.hidden(),
        enabled: c.enabled,
        subnet: c.subnet,
        blocked: c.blocked.iter().map(MacAddr::to_string).collect(),
    }
}

/// Parses the file content, keeping only valid entries. The error text of
/// a corrupt file comes from serde_json and may quote a fragment of the
/// file, so it is not included (the file holds passwords).
fn parse(content: &str) -> (BTreeMap<String, HotspotConfig>, Option<String>) {
    let Ok(file) = serde_json::from_str::<FileFormat>(content) else {
        return (
            BTreeMap::new(),
            Some("corrupt file; treating as empty".into()),
        );
    };
    let mut entries = BTreeMap::new();
    let mut subnets = BTreeSet::new();
    let mut dropped_entries = 0usize;
    let mut dropped_macs = 0usize;
    for entry in file.hotspots {
        match from_file(entry, &mut dropped_macs) {
            Some(c) if !entries.contains_key(&c.iface) && subnets.insert(c.subnet) => {
                entries.insert(c.iface.clone(), c);
            }
            _ => dropped_entries += 1,
        }
    }
    let mut notes = Vec::new();
    if dropped_entries > 0 {
        notes.push(format!(
            "ignored {dropped_entries} invalid or duplicate hotspot(s)"
        ));
    }
    if dropped_macs > 0 {
        notes.push(format!(
            "ignored {dropped_macs} invalid or excess blocked MAC(s)"
        ));
    }
    let warning = (!notes.is_empty()).then(|| notes.join("; "));
    (entries, warning)
}

fn from_file(e: FileEntry, dropped_macs: &mut usize) -> Option<HotspotConfig> {
    validate_iface_name(&e.iface).ok()?;
    validate_ssid(&e.ssid).ok()?;
    if !(SUBNET_MIN..=SUBNET_MAX).contains(&e.subnet) {
        return None;
    }
    let password = Password::new(e.password).ok()?;
    let mut blocked = BTreeSet::new();
    for mac in &e.blocked {
        match mac.parse::<MacAddr>() {
            Ok(mac) if blocked.len() < MAX_BLOCKED => {
                blocked.insert(mac);
            }
            _ => *dropped_macs += 1,
        }
    }
    Some(HotspotConfig {
        iface: e.iface,
        settings: HotspotSettings::from_parts(e.ssid, password, e.band, e.hidden),
        enabled: e.enabled,
        subnet: e.subnet,
        blocked,
    })
}
