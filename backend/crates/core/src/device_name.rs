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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trims_whitespace_and_newline() {
        assert_eq!(advertised_name("  my-pi\n").as_deref(), Some("my-pi"));
    }

    #[test]
    fn drops_disallowed_chars() {
        assert_eq!(advertised_name("pi gw!").as_deref(), Some("pigw"));
        assert_eq!(advertised_name("pï-ü_1.lan").as_deref(), Some("p-_1.lan"));
    }

    #[test]
    fn keeps_allowed_punctuation() {
        assert_eq!(
            advertised_name("Garage_Pi-2.local").as_deref(),
            Some("Garage_Pi-2.local")
        );
    }

    #[test]
    fn truncates_to_max_len() {
        let long = "a".repeat(64);
        let name = advertised_name(&long).unwrap();
        assert_eq!(name.len(), MAX_ADV_NAME_LEN);

        let exact = "b".repeat(MAX_ADV_NAME_LEN);
        assert_eq!(advertised_name(&exact).as_deref(), Some(exact.as_str()));
    }

    #[test]
    fn truncation_counts_bytes_after_filtering() {
        // Multi-byte chars are dropped before truncation, so the result is
        // always ASCII and at most MAX_ADV_NAME_LEN bytes.
        let input = format!("{}{}", "é".repeat(30), "x".repeat(30));
        let name = advertised_name(&input).unwrap();
        assert_eq!(name, "x".repeat(MAX_ADV_NAME_LEN));
        assert!(name.is_ascii());
    }

    #[test]
    fn empty_or_fully_invalid_is_none() {
        assert_eq!(advertised_name(""), None);
        assert_eq!(advertised_name("   \n"), None);
        assert_eq!(advertised_name("!!!"), None);
    }
}
