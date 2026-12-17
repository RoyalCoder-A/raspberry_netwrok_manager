//! BLE advertised-name derivation.
//!
//! The Pi advertises its hostname so the app can tell several Pis apart. The
//! raw hostname is sanitized here so it is safe and small enough to put in the
//! BLE scan response.

/// Maximum length, in bytes, of a derived advertised name. Keeps the local
/// name inside the 31-byte scan response.
pub const MAX_ADV_NAME_LEN: usize = 20;

/// Derives a BLE local name from a raw hostname.
///
/// Trims the input, keeps only ASCII alphanumerics, `-`, `_` and `.`, and
/// truncates the result to [`MAX_ADV_NAME_LEN`] bytes. Returns `None` if
/// nothing is left.
pub fn advertised_name(raw_hostname: &str) -> Option<String> {
    let name: String = raw_hostname
        .trim()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
        .take(MAX_ADV_NAME_LEN) // all kept chars are ASCII: 1 char == 1 byte
        .collect();
    (!name.is_empty()).then_some(name)
}
