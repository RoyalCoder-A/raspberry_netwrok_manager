//! API token for the HTTP API.
//!
//! The token is 32 random bytes from the OS RNG, hex-encoded (64 lowercase
//! characters). It is persisted to a file with mode `0600`, so it survives
//! restarts, and handed to the app over a PIN-gated BLE characteristic.

use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

/// Number of random bytes in a token.
pub const TOKEN_BYTES: usize = 32;
/// Length of the hex-encoded token.
pub const TOKEN_HEX_LEN: usize = TOKEN_BYTES * 2;

/// The API bearer token. `Debug` never prints the secret.
#[derive(Clone)]
pub struct ApiToken(String);

impl fmt::Debug for ApiToken {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_tuple("ApiToken").field(&"<redacted>").finish()
    }
}

impl ApiToken {
    /// Loads the token from `path`, or creates a new one there.
    ///
    /// - A missing file is created (parent directories too, mode `0700`).
    /// - A file whose content (ignoring surrounding whitespace) isn't exactly
    ///   64 lowercase hex characters is replaced with a fresh token.
    /// - New files are written to a temporary file created exclusively with
    ///   mode `0600` and then atomically renamed into place.
    /// - An existing valid file with looser permissions is tightened to `0600`.
    pub fn load_or_create(path: &Path) -> io::Result<Self> {
        match fs::read_to_string(path) {
            Ok(content) => {
                let candidate = content.trim();
                if is_valid_token(candidate) {
                    restrict_permissions(path)?;
                    return Ok(Self(candidate.to_owned()));
                }
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            // Not UTF-8: treat as invalid and regenerate.
            Err(e) if e.kind() == io::ErrorKind::InvalidData => {}
            Err(e) => return Err(e),
        }
        let token = Self::generate()?;
        write_atomically(path, token.0.as_bytes())?;
        Ok(token)
    }

    /// Generates a new random token (not persisted).
    pub fn generate() -> io::Result<Self> {
        let mut bytes = [0u8; TOKEN_BYTES];
        getrandom::fill(&mut bytes).map_err(|e| io::Error::other(e.to_string()))?;
        Ok(Self(hex_encode(&bytes)))
    }

    /// Compares `candidate` with the token in constant time (relative to the
    /// candidate's content; the token length is public).
    pub fn verify(&self, candidate: &str) -> bool {
        constant_time_eq(candidate.as_bytes(), self.0.as_bytes())
    }

    /// The token itself. Only for handing it to an authorized client (the BLE
    /// Token characteristic); never log it.
    pub fn expose(&self) -> &str {
        &self.0
    }
}

fn is_valid_token(s: &str) -> bool {
    s.len() == TOKEN_HEX_LEN && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(char::from(HEX[usize::from(b >> 4)]));
        out.push(char::from(HEX[usize::from(b & 0x0f)]));
    }
    out
}

fn constant_time_eq(a: &[u8], secret: &[u8]) -> bool {
    let mut diff = u8::from(a.len() != secret.len());
    for (i, &s) in secret.iter().enumerate() {
        diff |= a.get(i).copied().unwrap_or(0) ^ s;
    }
    std::hint::black_box(diff) == 0
}

fn tmp_path(path: &Path) -> PathBuf {
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "api-token".to_owned());
    path.with_file_name(format!(".{name}.tmp"))
}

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

#[cfg(unix)]
fn restrict_permissions(path: &Path) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let mode = fs::metadata(path)?.permissions().mode();
    if mode & 0o077 != 0 {
        fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
    }
    Ok(())
}

#[cfg(not(unix))]
fn restrict_permissions(_path: &Path) -> io::Result<()> {
    Ok(())
}
