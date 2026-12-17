//! Renders the nftables ruleset that isolates hotspot clients.
//!
//! The ruleset owns one table, [`FIREWALL_TABLE`], and always replaces it
//! completely (create, delete, re-create), so loading it with `nft -f` is
//! idempotent. With hotspots enabled it looks like this:
//!
//! ```text
//! table inet rpi_netmgr_hotspot
//! delete table inet rpi_netmgr_hotspot
//! table inet rpi_netmgr_hotspot {
//!   chain prerouting {
//!     type filter hook prerouting priority -150; policy accept;
//!     iifname "wlan0" ether saddr { aa:bb:cc:dd:ee:ff } drop
//!   }
//!   chain forward {
//!     type filter hook forward priority -150; policy accept;
//!     iifname { "wlan0" } drop
//!     oifname { "wlan0" } drop
//!   }
//! }
//! ```
//!
//! With no hotspot enabled, only the first two lines remain (the table is
//! removed). Only validated interface names and MACs re-rendered from their
//! parsed bytes are written; no user string is copied verbatim.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;

use super::MacAddr;
use crate::Result;
use crate::wifi::validate_iface_name;

/// The nftables table (family `inet`) the ruleset owns.
pub const FIREWALL_TABLE: &str = "rpi_netmgr_hotspot";

/// Renders the complete ruleset.
///
/// - `enabled_ifaces`: interfaces with an enabled hotspot. Forwarding from
///   and to each of them is dropped.
/// - `blocked`: blocked client MACs per interface. Only entries of enabled
///   interfaces are rendered; interfaces without MACs get no rule.
///
/// Errors: [`crate::Error::InvalidInput`] if an interface name (from either
/// argument) is invalid. Interface names are validated, so quoting them is
/// safe.
pub fn render_firewall(
    enabled_ifaces: &BTreeSet<String>,
    blocked: &BTreeMap<String, BTreeSet<MacAddr>>,
) -> Result<String> {
    for iface in enabled_ifaces.iter().chain(blocked.keys()) {
        validate_iface_name(iface)?;
    }

    let mut out = String::new();
    // `writeln!` into a `String` can't fail.
    let _ = writeln!(out, "table inet {FIREWALL_TABLE}");
    let _ = writeln!(out, "delete table inet {FIREWALL_TABLE}");
    if enabled_ifaces.is_empty() {
        return Ok(out);
    }

    let _ = writeln!(out, "table inet {FIREWALL_TABLE} {{");
    let _ = writeln!(out, "  chain prerouting {{");
    let _ = writeln!(
        out,
        "    type filter hook prerouting priority -150; policy accept;"
    );
    for iface in enabled_ifaces {
        let Some(macs) = blocked.get(iface).filter(|m| !m.is_empty()) else {
            continue;
        };
        let list = macs
            .iter()
            .map(MacAddr::to_string)
            .collect::<Vec<_>>()
            .join(", ");
        let _ = writeln!(out, "    iifname \"{iface}\" ether saddr {{ {list} }} drop");
    }
    let _ = writeln!(out, "  }}");

    let ifaces = enabled_ifaces
        .iter()
        .map(|i| format!("\"{i}\""))
        .collect::<Vec<_>>()
        .join(", ");
    let _ = writeln!(out, "  chain forward {{");
    let _ = writeln!(
        out,
        "    type filter hook forward priority -150; policy accept;"
    );
    let _ = writeln!(out, "    iifname {{ {ifaces} }} drop");
    let _ = writeln!(out, "    oifname {{ {ifaces} }} drop");
    let _ = writeln!(out, "  }}");
    let _ = writeln!(out, "}}");
    Ok(out)
}
