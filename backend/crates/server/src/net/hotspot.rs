//! [`HotspotBackend`](rpi_netmgr_core::hotspot::HotspotBackend) on the Pi.
//!
//! - Access point profile and activation: NetworkManager over D-Bus (see
//!   [`super::nm`]).
//! - Firewall: `nft -f <file>` as a systemd transient oneshot unit (see
//!   [`super::systemd::FirewallRunner`]). The server spawns no process.
//! - Connected stations: wpa_supplicant over D-Bus (`fi.w1.wpa_supplicant1`:
//!   `GetInterface(iface)` → `Stations` → `Station.Address`), best effort.
//!   If that fails, complete entries (flag `0x2`) of `/proc/net/arp` on the
//!   interface are used instead.
//! - DHCP leases: at most [`LEASES_MAX_BYTES`] of NetworkManager's dnsmasq
//!   lease file [`lease_file`]`(iface)`, parsed by core's [`parse_leases`].
//!
//! Every `iface` comes validated from [`rpi_netmgr_core::hotspot::HotspotService`];
//! [`lease_file`] validates it again before it becomes part of a path. The
//! file readers and the ARP parser are plain code that compiles everywhere.

#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

use std::fs::File;
use std::io::{self, Read};
use std::path::Path;

use rpi_netmgr_core::{
    Error, Result,
    hotspot::{LEASES_MAX_BYTES, Lease, MacAddr, lease_file, parse_leases},
};

#[cfg(target_os = "linux")]
pub use dbus::NmHotspotBackend;

/// The kernel's IPv4 neighbour table.
pub const ARP_PATH: &str = "/proc/net/arp";
/// Max bytes read from [`ARP_PATH`].
pub const ARP_MAX_BYTES: u64 = 256 * 1024;
/// `ATF_COM`: the ARP entry is complete (the neighbour answered).
const ATF_COM: u32 = 0x2;

/// Reads at most `limit` bytes of `path` as (lossy) UTF-8. A missing file is
/// `Ok(None)`. Blocking.
fn read_bounded(path: &Path, limit: u64) -> io::Result<Option<String>> {
    let file = match File::open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e),
    };
    let mut buf = Vec::new();
    file.take(limit).read_to_end(&mut buf)?;
    Ok(Some(String::from_utf8_lossy(&buf).into_owned()))
}

/// The DHCP leases of `iface` (see the module docs). A missing file means no
/// leases. Blocking.
///
/// Errors: [`Error::InvalidInput`] for an invalid interface name,
/// [`Error::Command`] if the file can't be read.
pub fn read_leases(iface: &str) -> Result<Vec<Lease>> {
    let path = lease_file(iface)?;
    match read_bounded(&path, LEASES_MAX_BYTES) {
        Ok(Some(content)) => Ok(parse_leases(&content)),
        Ok(None) => Ok(Vec::new()),
        Err(e) => Err(Error::Command(format!(
            "reading the DHCP leases of {iface} failed: {e}"
        ))),
    }
}

/// MACs of the complete ARP entries on `iface`. A missing table means none.
/// Blocking.
pub fn read_arp_stations(iface: &str) -> Result<Vec<MacAddr>> {
    match read_bounded(Path::new(ARP_PATH), ARP_MAX_BYTES) {
        Ok(Some(content)) => Ok(parse_arp(&content, iface)),
        Ok(None) => Ok(Vec::new()),
        Err(e) => Err(Error::Command(format!("reading {ARP_PATH} failed: {e}"))),
    }
}

/// Parses `/proc/net/arp` (`IP address  HW type  Flags  HW address  Mask
/// Device`, one header line) and returns the MACs of complete entries
/// (flag `0x2`) on `iface`, without duplicates and the all-zero MAC.
/// Malformed lines are ignored.
pub fn parse_arp(content: &str, iface: &str) -> Vec<MacAddr> {
    let mut macs: Vec<MacAddr> = content
        .lines()
        .skip(1)
        .filter_map(|line| {
            let fields: Vec<&str> = line.split_ascii_whitespace().collect();
            let [_ip, _hw_type, flags, mac, _mask, device] = fields.as_slice() else {
                return None;
            };
            let flags = u32::from_str_radix(flags.strip_prefix("0x")?, 16).ok()?;
            let mac: MacAddr = mac.parse().ok()?;
            (*device == iface && flags & ATF_COM != 0 && mac.octets() != [0; 6]).then_some(mac)
        })
        .collect();
    macs.sort_unstable();
    macs.dedup();
    macs
}

/// Runs a blocking read off the async runtime.
async fn blocking<T: Send + 'static>(f: impl FnOnce() -> Result<T> + Send + 'static) -> Result<T> {
    tokio::task::spawn_blocking(f)
        .await
        .map_err(|e| Error::Command(format!("file read task failed: {e}")))?
}

#[cfg(target_os = "linux")]
mod dbus {
    use std::path::Path;

    use rpi_netmgr_core::{
        Result,
        hotspot::{BoxFuture, HotspotBackend, HotspotProfile, Lease, LinkState, MacAddr},
    };
    use zbus::{Connection, proxy::CacheProperties};

    use super::{blocking, read_arp_stations, read_leases};
    use crate::net::nm::NmBackend;
    use crate::net::systemd::{FirewallRunner, nft_installed};

    const WPAS_SERVICE: &str = "fi.w1.wpa_supplicant1";

    mod proxies {
        use zbus::{OwnedObjectPath, proxy};

        #[proxy(
            interface = "fi.w1.wpa_supplicant1",
            default_service = "fi.w1.wpa_supplicant1",
            default_path = "/fi/w1/wpa_supplicant1"
        )]
        pub trait Supplicant {
            fn get_interface(&self, ifname: &str) -> zbus::Result<OwnedObjectPath>;
        }

        #[proxy(
            interface = "fi.w1.wpa_supplicant1.Interface",
            default_service = "fi.w1.wpa_supplicant1"
        )]
        pub trait SupplicantInterface {
            #[zbus(property(emits_changed_signal = "false"))]
            fn stations(&self) -> zbus::Result<Vec<OwnedObjectPath>>;
        }

        #[proxy(
            interface = "fi.w1.wpa_supplicant1.Station",
            default_service = "fi.w1.wpa_supplicant1"
        )]
        pub trait Station {
            #[zbus(property(emits_changed_signal = "false"))]
            fn address(&self) -> zbus::Result<Vec<u8>>;
        }
    }

    use proxies::{StationProxy, SupplicantInterfaceProxy, SupplicantProxy};

    /// Stations of `iface` as reported by wpa_supplicant. Stations that
    /// vanish mid-read or report a malformed address are skipped.
    async fn wpas_stations(conn: &Connection, iface: &str) -> zbus::Result<Vec<MacAddr>> {
        let supplicant = SupplicantProxy::builder(conn)
            .cache_properties(CacheProperties::No)
            .build()
            .await?;
        let path = supplicant.get_interface(iface).await?;
        let interface = SupplicantInterfaceProxy::builder(conn)
            .destination(WPAS_SERVICE)
            .path(path)
            .cache_properties(CacheProperties::No)
            .build()
            .await?;
        let mut macs = Vec::new();
        for station in interface.stations().await? {
            let read = async {
                StationProxy::builder(conn)
                    .destination(WPAS_SERVICE)
                    .path(station)
                    .cache_properties(CacheProperties::No)
                    .build()
                    .await?
                    .address()
                    .await
            };
            if let Ok(bytes) = read.await
                && let Ok(octets) = <[u8; 6]>::try_from(bytes.as_slice())
            {
                macs.push(MacAddr::new(octets));
            }
        }
        macs.sort_unstable();
        macs.dedup();
        Ok(macs)
    }

    /// [`HotspotBackend`] on NetworkManager, wpa_supplicant, dnsmasq lease
    /// files and nftables through systemd. See the module docs.
    #[derive(Debug, Default)]
    pub struct NmHotspotBackend {
        nm: NmBackend,
        firewall: FirewallRunner,
    }

    impl NmHotspotBackend {
        pub fn new() -> Self {
            Self::default()
        }

        /// The service only calls this while the link state is `On` (see
        /// `HotspotBackend::stations`), so the AP isn't checked again here.
        async fn stations_impl(&self, iface: &str) -> Result<Vec<MacAddr>> {
            let from_wpas = match self.nm.bus().await {
                Ok(conn) => wpas_stations(&conn, iface).await.map_err(|e| e.to_string()),
                Err(e) => Err(e.to_string()),
            };
            match from_wpas {
                Ok(macs) => Ok(macs),
                Err(e) => {
                    tracing::debug!(error = %e, iface, "wpa_supplicant stations unavailable; using ARP");
                    let iface = iface.to_owned();
                    blocking(move || read_arp_stations(&iface)).await
                }
            }
        }
    }

    impl HotspotBackend for NmHotspotBackend {
        fn apply_profile<'a>(
            &'a self,
            iface: &'a str,
            profile: &'a HotspotProfile,
        ) -> BoxFuture<'a, Result<()>> {
            Box::pin(self.nm.apply_ap_profile(iface, profile))
        }

        fn activate<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<()>> {
            Box::pin(self.nm.activate_ap(iface))
        }

        fn deactivate<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<()>> {
            Box::pin(self.nm.deactivate_ap(iface))
        }

        fn delete_profile<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<()>> {
            Box::pin(self.nm.delete_ap_profile(iface))
        }

        fn link_state<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<LinkState>> {
            Box::pin(self.nm.ap_state(iface))
        }

        fn stations<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<Vec<MacAddr>>> {
            Box::pin(self.stations_impl(iface))
        }

        fn leases<'a>(&'a self, iface: &'a str) -> BoxFuture<'a, Result<Vec<Lease>>> {
            let iface = iface.to_owned();
            Box::pin(blocking(move || read_leases(&iface)))
        }

        fn apply_firewall<'a>(&'a self, path: &'a Path) -> BoxFuture<'a, Result<()>> {
            Box::pin(self.firewall.load(path))
        }

        fn firewall_available(&self) -> bool {
            nft_installed()
        }

        fn ap_profile_ifaces(&self) -> BoxFuture<'_, Result<Vec<String>>> {
            Box::pin(self.nm.ap_profile_ifaces())
        }
    }
}
