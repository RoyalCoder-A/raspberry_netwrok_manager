//! On-disk storage of VPN configs under `VPN_DIR` (mode `0700`):
//!
//! - `index.json`: `{"configs":[{"id","name","autoconnect","username","proxy"}]}`
//!   (no passwords);
//! - `<id>/source.ovpn`: the sanitized upload;
//! - `<id>/openvpn.conf`: the generated config `openvpn` runs with;
//! - `<id>/auth.txt`, `<id>/proxy-auth.txt`: `user\npass\n`, only when set.
//!
//! Every file is written atomically with mode `0600` (see
//! [`crate::fsutil::write_atomically`]); config directories are `0700`.
//! All methods do blocking `std::fs` I/O. They are called by
//! [`super::VpnService`] while it holds the store lock, never across an
//! `.await`.

use std::collections::BTreeMap;
use std::fmt;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use super::sanitize::sanitize;
use super::{MAX_CONFIGS, generate, validate_name, validate_proxy_host, validate_secret_field};
use crate::fsutil::{
    LoadWarning, create_private_dir, ensure_private_dir, remove_dir_if_exists,
    remove_file_if_exists, write_atomically,
};
use crate::{Error, Result};

pub(crate) const INDEX_FILE: &str = "index.json";
pub(crate) const SOURCE_FILE: &str = "source.ovpn";
pub(crate) const CONF_FILE: &str = "openvpn.conf";
pub(crate) const AUTH_FILE: &str = "auth.txt";
pub(crate) const PROXY_AUTH_FILE: &str = "proxy-auth.txt";

/// Proxy settings as stored in the index (no password).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct StoredProxy {
    pub(crate) host: String,
    pub(crate) port: u16,
    pub(crate) username: Option<String>,
}

/// One index entry (no password).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Entry {
    pub(crate) id: u8,
    pub(crate) name: String,
    pub(crate) autoconnect: bool,
    pub(crate) username: Option<String>,
    pub(crate) proxy: Option<StoredProxy>,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct IndexFile {
    configs: Vec<Entry>,
}

/// File content that must never be printed (`user\npass\n`).
#[derive(Clone)]
pub(crate) struct Secret(pub(crate) String);

impl fmt::Debug for Secret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Secret(<redacted>)")
    }
}

/// What to do with a secret file on [`VpnStore::update`].
#[derive(Debug, Clone)]
pub(crate) enum SecretChange {
    Keep,
    Write(Secret),
    Remove,
}

/// The files of one config to write.
#[derive(Debug)]
pub(crate) struct Files {
    /// New `source.ovpn`; `None` keeps the current one.
    pub(crate) source: Option<String>,
    pub(crate) conf: String,
    pub(crate) auth: SecretChange,
    pub(crate) proxy_auth: SecretChange,
}

/// The stored VPN configs. Not internally synchronized: [`super::VpnService`]
/// keeps it behind a `Mutex`. The in-memory index only changes after
/// `index.json` was written successfully.
#[derive(Debug)]
pub struct VpnStore {
    dir: PathBuf,
    entries: BTreeMap<u8, Entry>,
}

impl VpnStore {
    /// Loads `<dir>/index.json`. `dir` is made absolute (the generated
    /// `openvpn.conf` refers to files by absolute path). Never fails: a
    /// missing index is an empty store without a warning; an unreadable or
    /// corrupt index is an empty store plus a [`LoadWarning`]; invalid or
    /// duplicate entries are dropped with a warning.
    ///
    /// Then every stored config's `openvpn.conf` is regenerated from its
    /// `source.ovpn`, so configs stored by an older version get the current
    /// server-owned tail. A file is only rewritten if its content differs;
    /// configs that can't be regenerated keep their file and are reported in
    /// the warning. Blocking I/O (small reads, rare writes).
    pub fn load(dir: impl Into<PathBuf>) -> (Self, Option<LoadWarning>) {
        let dir = dir.into();
        let dir = std::path::absolute(&dir).unwrap_or(dir);
        let path = dir.join(INDEX_FILE);
        let (entries, warning) = match fs::read_to_string(&path) {
            Ok(content) => parse(&content),
            Err(e) if e.kind() == io::ErrorKind::NotFound => (BTreeMap::new(), None),
            Err(e) => (
                BTreeMap::new(),
                Some(format!("could not read file ({e}); treating as empty")),
            ),
        };
        let store = Self { dir, entries };
        let mut notes: Vec<String> = warning.into_iter().collect();
        let failed = store.regenerate_confs();
        if !failed.is_empty() {
            let ids: Vec<String> = failed.iter().map(u8::to_string).collect();
            notes.push(format!(
                "could not regenerate openvpn.conf of config(s) {}",
                ids.join(", ")
            ));
        }
        let warning = (!notes.is_empty())
            .then(|| LoadWarning::new(format!("{}: {}", path.display(), notes.join("; "))));
        (store, warning)
    }

    /// Regenerates `<id>/openvpn.conf` of every entry (written only when it
    /// changed). Returns the ids that failed.
    fn regenerate_confs(&self) -> Vec<u8> {
        let mut failed = Vec::new();
        for entry in self.entries.values() {
            let id = entry.id;
            let ok = (|| {
                let sanitized = sanitize(&self.read_source(id).ok()?).ok()?;
                let conf = generate(
                    self,
                    id,
                    &sanitized,
                    entry.username.is_some(),
                    entry.proxy.as_ref(),
                )
                .ok()?;
                let path = self.file(id, CONF_FILE);
                if fs::read_to_string(&path).ok().as_deref() != Some(conf.as_str()) {
                    write_atomically(&path, conf.as_bytes()).ok()?;
                }
                Some(())
            })();
            if ok.is_none() {
                failed.push(id);
            }
        }
        failed
    }

    /// The (absolute) storage directory.
    pub fn dir(&self) -> &Path {
        &self.dir
    }

    /// Number of stored configs.
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    /// Whether no config is stored.
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub(crate) fn entries(&self) -> Vec<Entry> {
        self.entries.values().cloned().collect()
    }

    pub(crate) fn get(&self, id: u8) -> Result<&Entry> {
        self.entries
            .get(&id)
            .ok_or_else(|| Error::NotFound(format!("VPN config {id}")))
    }

    pub(crate) fn config_dir(&self, id: u8) -> PathBuf {
        self.dir.join(id.to_string())
    }

    pub(crate) fn file(&self, id: u8, name: &str) -> PathBuf {
        self.config_dir(id).join(name)
    }

    /// Reads `<id>/source.ovpn`.
    pub(crate) fn read_source(&self, id: u8) -> Result<String> {
        fs::read_to_string(self.file(id, SOURCE_FILE))
            .map_err(|e| Error::Command(format!("could not read VPN config {id}: {e}")))
    }

    /// [`Error::Conflict`] if another config (not `except`) already has
    /// `name` (case-insensitive).
    pub(crate) fn check_name_free(&self, name: &str, except: Option<u8>) -> Result<()> {
        let lower = name.to_lowercase();
        if self
            .entries
            .values()
            .any(|e| Some(e.id) != except && e.name.to_lowercase() == lower)
        {
            return Err(Error::Conflict(format!(
                "a VPN config named \"{name}\" already exists"
            )));
        }
        Ok(())
    }

    /// The lowest free id in `1..=MAX_CONFIGS`, else [`Error::Conflict`].
    pub(crate) fn next_id(&self) -> Result<u8> {
        (1..=MAX_CONFIGS)
            .find(|id| !self.entries.contains_key(id))
            .ok_or_else(|| {
                Error::Conflict(format!("at most {MAX_CONFIGS} VPN configs can be stored"))
            })
    }

    /// Stores a new config under `entry.id` (from [`Self::next_id`]): clears
    /// any leftover `<id>/` directory, writes the files, then the index. On
    /// error everything written is removed again.
    pub(crate) fn create(&mut self, entry: Entry, files: &Files) -> Result<()> {
        let id = entry.id;
        let result = (|| {
            ensure_private_dir(&self.dir)?;
            let dir = self.config_dir(id);
            remove_dir_if_exists(&dir)?;
            create_private_dir(&dir)?;
            self.write_files(id, files)?;
            self.persist_with(entry)
        })();
        if result.is_err() {
            let _ = remove_dir_if_exists(&self.config_dir(id));
        }
        result.map_err(save_error)
    }

    /// Rewrites the files of an existing config, then the index entry.
    /// Secret files are written before `openvpn.conf` and removed after it,
    /// so the config never references a missing file. Not transactional: if
    /// the index write fails, the files are already updated.
    pub(crate) fn update(&mut self, entry: Entry, files: &Files) -> Result<()> {
        let result = (|| {
            ensure_private_dir(&self.dir)?;
            create_private_dir(&self.config_dir(entry.id))?;
            self.write_files(entry.id, files)?;
            self.persist_with(entry)
        })();
        result.map_err(save_error)
    }

    /// Changes only the index entry (e.g. `autoconnect` or the name).
    pub(crate) fn set_entry(&mut self, entry: Entry) -> Result<()> {
        ensure_private_dir(&self.dir)
            .and_then(|()| self.persist_with(entry))
            .map_err(save_error)
    }

    /// Removes `<id>/` (credentials first), then the index entry. If the
    /// directory can't be removed, the entry stays so the delete can be
    /// retried.
    pub(crate) fn remove(&mut self, id: u8) -> Result<()> {
        let result = (|| {
            remove_file_if_exists(&self.file(id, AUTH_FILE))?;
            remove_file_if_exists(&self.file(id, PROXY_AUTH_FILE))?;
            remove_dir_if_exists(&self.config_dir(id))?;
            let mut next = self.entries.clone();
            next.remove(&id);
            self.persist(next)
        })();
        result.map_err(save_error)
    }

    /// Removes the directory of every id in `1..=MAX_CONFIGS` (credentials
    /// first), stored or leftover, then writes an empty index. Returns how
    /// many index entries were removed and one message per failure. An
    /// entry whose directory can't be removed stays in the index.
    pub(crate) fn remove_all(&mut self) -> (usize, Vec<String>) {
        let mut errors = Vec::new();
        let mut failed = Vec::new();
        for id in 1..=MAX_CONFIGS {
            let result = remove_file_if_exists(&self.file(id, AUTH_FILE))
                .and_then(|()| remove_file_if_exists(&self.file(id, PROXY_AUTH_FILE)))
                .and_then(|()| remove_dir_if_exists(&self.config_dir(id)));
            if let Err(e) = result {
                errors.push(format!(
                    "could not remove the files of VPN config {id}: {e}"
                ));
                failed.push(id);
            }
        }
        let next: BTreeMap<u8, Entry> = self
            .entries
            .iter()
            .filter(|(id, _)| failed.contains(id))
            .map(|(id, e)| (*id, e.clone()))
            .collect();
        let before = self.entries.len();
        if next.len() == before && !self.dir.join(INDEX_FILE).exists() {
            return (0, errors);
        }
        match self.persist(next) {
            Ok(()) => (before - self.entries.len(), errors),
            Err(e) => {
                errors.push(save_error(e).to_string());
                (0, errors)
            }
        }
    }

    fn write_files(&self, id: u8, files: &Files) -> io::Result<()> {
        let secrets = [
            (AUTH_FILE, &files.auth),
            (PROXY_AUTH_FILE, &files.proxy_auth),
        ];
        for (name, change) in &secrets {
            if let SecretChange::Write(secret) = change {
                write_atomically(&self.file(id, name), secret.0.as_bytes())?;
            }
        }
        if let Some(source) = &files.source {
            write_atomically(&self.file(id, SOURCE_FILE), source.as_bytes())?;
        }
        write_atomically(&self.file(id, CONF_FILE), files.conf.as_bytes())?;
        for (name, change) in &secrets {
            if let SecretChange::Remove = change {
                remove_file_if_exists(&self.file(id, name))?;
            }
        }
        Ok(())
    }

    fn persist_with(&mut self, entry: Entry) -> io::Result<()> {
        let mut next = self.entries.clone();
        next.insert(entry.id, entry);
        self.persist(next)
    }

    fn persist(&mut self, next: BTreeMap<u8, Entry>) -> io::Result<()> {
        let file = IndexFile {
            configs: next.values().cloned().collect(),
        };
        let json = serde_json::to_vec(&file).map_err(io::Error::other)?;
        write_atomically(&self.dir.join(INDEX_FILE), &json)?;
        self.entries = next;
        Ok(())
    }
}

fn save_error(e: io::Error) -> Error {
    Error::Command(format!("could not save VPN config: {e}"))
}

/// Parses the index, keeping only valid entries with unique ids and names.
fn parse(content: &str) -> (BTreeMap<u8, Entry>, Option<String>) {
    let file: IndexFile = match serde_json::from_str(content) {
        Ok(file) => file,
        Err(e) => {
            return (
                BTreeMap::new(),
                Some(format!("corrupt file ({e}); treating as empty")),
            );
        }
    };
    let total = file.configs.len();
    let mut entries = BTreeMap::new();
    let mut names = std::collections::HashSet::new();
    for entry in file.configs {
        let valid = (1..=MAX_CONFIGS).contains(&entry.id)
            && !entries.contains_key(&entry.id)
            && validate_name(&entry.name).is_ok()
            && entry
                .username
                .as_deref()
                .is_none_or(|u| validate_secret_field("username", u).is_ok())
            && entry.proxy.as_ref().is_none_or(|p| {
                validate_proxy_host(&p.host).is_ok()
                    && p.port != 0
                    && p.username
                        .as_deref()
                        .is_none_or(|u| validate_secret_field("username", u).is_ok())
            })
            && names.insert(entry.name.to_lowercase());
        if valid {
            entries.insert(entry.id, entry);
        }
    }
    let dropped = total - entries.len();
    let warning = (dropped > 0).then(|| format!("ignored {dropped} invalid or duplicate entries"));
    (entries, warning)
}
