//! Persisted set of *freed* Wi-Fi interfaces.
//!
//! A freed interface is disconnected and kept from autoconnecting so a later
//! feature (e.g. a hotspot) can use it. NetworkManager's per-device
//! autoconnect flag is runtime-only, so the set is stored on disk and
//! re-applied by [`crate::wifi::WifiService::reconcile_free`].
//!
//! File format (UTF-8 JSON): `{"ifaces":["wlan0", …]}`.
//!
//! - Writes go to a temporary file created exclusively with mode `0600`,
//!   which is then atomically renamed into place. Missing parent directories
//!   are created with mode `0700`.
//! - A missing file is an empty set. An unreadable or corrupt file is also an
//!   empty set; [`FreeStore::load`] returns a [`LoadWarning`] so the caller
//!   can log it (this crate has no logging dependency). Invalid names in an
//!   otherwise valid file are dropped and reported the same way.
//!
//! All methods do small, blocking `std::fs` I/O (a few bytes). Calling them
//! from async code is fine; they must not be called while holding a lock
//! across an `.await`.

use std::collections::BTreeSet;
use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::wifi::validate_iface_name;

/// On-disk representation.
#[derive(Debug, Default, Serialize, Deserialize)]
struct FileFormat {
    ifaces: Vec<String>,
}

/// Why [`FreeStore::load`] ignored (part of) the stored file. The store is
/// still usable; the next successful write replaces the file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoadWarning(String);

impl LoadWarning {
    /// Human-readable description, suitable for logging.
    pub fn message(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for LoadWarning {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// The set of freed interface names, mirrored to a JSON file.
///
/// The in-memory set only changes after the file was written successfully,
/// so memory and disk never disagree. Not internally synchronized: share it
/// behind a `Mutex` (as [`crate::wifi::WifiService`] does).
#[derive(Debug)]
pub struct FreeStore {
    path: PathBuf,
    ifaces: BTreeSet<String>,
}

impl FreeStore {
    /// Loads the set from `path`. Never fails: a missing file yields an empty
    /// set without a warning; an unreadable or corrupt file yields an empty
    /// set plus a [`LoadWarning`]; invalid names are dropped with a warning.
    /// Nothing is written here.
    pub fn load(path: impl Into<PathBuf>) -> (Self, Option<LoadWarning>) {
        let path = path.into();
        let (ifaces, warning) = match fs::read_to_string(&path) {
            Ok(content) => parse(&content),
            Err(e) if e.kind() == io::ErrorKind::NotFound => (BTreeSet::new(), None),
            Err(e) => (
                BTreeSet::new(),
                Some(LoadWarning(format!(
                    "could not read file ({e}); treating as empty"
                ))),
            ),
        };
        let warning = warning.map(|w| LoadWarning(format!("{}: {}", path.display(), w.0)));
        (Self { path, ifaces }, warning)
    }

    /// The file this store persists to.
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// Whether `iface` is free.
    pub fn contains(&self, iface: &str) -> bool {
        self.ifaces.contains(iface)
    }

    /// All free interface names, sorted.
    pub fn names(&self) -> Vec<String> {
        self.ifaces.iter().cloned().collect()
    }

    /// Marks `iface` free and persists. Returns `Ok(false)` (without writing)
    /// if it was already free.
    ///
    /// Errors: [`io::ErrorKind::InvalidInput`] for an invalid name, or the
    /// I/O error of the write (the set is then unchanged).
    pub fn insert(&mut self, iface: &str) -> io::Result<bool> {
        validate_iface_name(iface)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e.to_string()))?;
        if self.ifaces.contains(iface) {
            return Ok(false);
        }
        let mut next = self.ifaces.clone();
        next.insert(iface.to_owned());
        self.persist(next)?;
        Ok(true)
    }

    /// Removes `iface` from the set and persists. Returns `Ok(false)`
    /// (without writing) if it wasn't free.
    ///
    /// Errors: the I/O error of the write (the set is then unchanged).
    pub fn remove(&mut self, iface: &str) -> io::Result<bool> {
        if !self.ifaces.contains(iface) {
            return Ok(false);
        }
        let mut next = self.ifaces.clone();
        next.remove(iface);
        self.persist(next)?;
        Ok(true)
    }

    fn persist(&mut self, next: BTreeSet<String>) -> io::Result<()> {
        let file = FileFormat {
            ifaces: next.iter().cloned().collect(),
        };
        let json = serde_json::to_vec(&file).map_err(io::Error::other)?;
        write_atomically(&self.path, &json)?;
        self.ifaces = next;
        Ok(())
    }
}

/// Parses the file content, keeping only valid names.
fn parse(content: &str) -> (BTreeSet<String>, Option<LoadWarning>) {
    let file: FileFormat = match serde_json::from_str(content) {
        Ok(file) => file,
        Err(e) => {
            return (
                BTreeSet::new(),
                Some(LoadWarning(format!(
                    "corrupt file ({e}); treating as empty"
                ))),
            );
        }
    };
    let total = file.ifaces.len();
    let ifaces: BTreeSet<String> = file
        .ifaces
        .into_iter()
        .filter(|name| validate_iface_name(name).is_ok())
        .collect();
    let dropped = total - ifaces.len();
    let warning = (dropped > 0).then(|| {
        LoadWarning(format!(
            "ignored {dropped} invalid or duplicate interface name(s)"
        ))
    });
    (ifaces, warning)
}

fn tmp_path(path: &Path) -> PathBuf {
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "free-ifaces.json".to_owned());
    path.with_file_name(format!(".{name}.tmp"))
}

/// Writes `content` to a fresh `0600` temp file next to `path`, fsyncs it and
/// renames it over `path`. The parent directory is created `0700` if missing.
fn write_atomically(path: &Path, content: &[u8]) -> io::Result<()> {
    if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
        create_private_dir(parent)?;
    }
    let tmp = tmp_path(path);
    match fs::remove_file(&tmp) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => return Err(e),
    }
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let result = (|| {
        let mut file = opts.open(&tmp)?;
        file.write_all(content)?;
        file.sync_all()?;
        drop(file);
        fs::rename(&tmp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    result
}

fn create_private_dir(dir: &Path) -> io::Result<()> {
    let mut builder = fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.create(dir)
}
