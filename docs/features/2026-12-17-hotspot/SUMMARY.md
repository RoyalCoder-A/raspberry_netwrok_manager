# Wi-Fi hotspot on a free interface
**Date:** 2026-12-17 · **Rounds:** 3 · **Status:** Done

## What
A **free** Wi-Fi interface can run a hotspot. In the app, the free interface's card has a Hotspot panel:
- turn the hotspot on or off;
- set the SSID, password (WPA2), band (2.4 or 5 GHz) and a hidden SSID;
- see the clients (MAC, IP, hostname, connected) and block or unblock them.

Clients get their own subnet `10.42.<k>.0/24` and can only reach the Pi. Nothing is forwarded, so a later routing feature can decide where their traffic goes. An enabled hotspot comes back after a reboot.

## How
- **Core:** `backend/crates/core/src/hotspot/`
  - The `HotspotService`, the `HotspotBackend` port and the store (`config.json` under `HOTSPOT_DIR`).
  - `render_firewall` and `parse_leases`.
  - A hotspot step shares `WifiService`'s per-interface hold.
  - While the hotspot is on, free, unfree and connect return `409 conflict: hotspot is on`, and `reconcile_free` leaves the interface alone.
- **Isolation (security boundary):** the app's own nftables table `inet rpi_netmgr_hotspot`.
  - It drops forwarding to and from hotspot interfaces, which overrides NetworkManager's shared-mode NAT.
  - It drops all traffic from blocked MACs in prerouting, which includes DHCP.
  - It is loaded with `nft -f`, run as a systemd transient oneshot unit, so the server itself spawns no process.
  - Order of steps: the firewall comes before activation, and it is relaxed only after the access point is down.
  - While a hotspot is enabled, the firewall is reloaded every 30 s. The file is rewritten only when the rules change.
- **NetworkManager access point:** `backend/crates/server/src/net/nm.rs`
  - Profile `rpi-netmgr-hotspot-<iface>`: AP mode, WPA2/RSN/CCMP, `pmf=1`, IPv4 shared at `10.42.k.1/24`, IPv6 disabled, autoconnect off.
  - It is updated in place and skipped when unchanged. The PSK is redacted from errors.
- **Clients:** `backend/crates/server/src/net/hotspot.rs` combines:
  - stations from wpa_supplicant over D-Bus, with `/proc/net/arp` as fallback;
  - the DHCP lease file `dnsmasq-<iface>.leases` (reads are bounded);
  - the blocked list.
- **IP discovery:** interfaces running a hotspot are left out of the IP the Pi reports, over HTTP (`GET /network`) and Bluetooth (`core/src/discovery.rs`).
- **API:** `routes.rs` adds:
  - `GET /hotspot`;
  - `PUT|DELETE /hotspot/{iface}`;
  - `POST /hotspot/{iface}/enable|disable`;
  - `GET /hotspot/{iface}/clients`;
  - `POST /hotspot/{iface}/clients/{mac}/block|unblock`.

  The startup check and the 30 s background check run the hotspot pass after the free-interface pass (`main.rs`).

## Changed files
- `backend/crates/core/src/hotspot/{mod,store,firewall,leases}.rs` (new), `wifi.rs`, `discovery.rs`, `lib.rs`: domain logic
- `backend/crates/server/src/net/{hotspot.rs (new),nm.rs,systemd.rs,mod.rs}`: NetworkManager, wpa_supplicant and the firewall runner; stub on non-Linux
- `backend/crates/server/src/{routes,state,config,main}.rs`, `ble/gatt.rs`: routes, `HOTSPOT_DIR`, wiring, IP exclusion
- `backend/README.md`, `backend/deploy/rpi-netmgr.service`: docs, hardware checklist; unit file comments only
- `frontend/lib/models/hotspot.dart`, `frontend/lib/features/hotspot/*` (new): models, controller, panel, settings and clients pages
- `frontend/lib/api/pi_api_client.dart`, `features/dashboard/*`, `features/wifi/{network_picker_controller,wifi_transport}.dart`: client calls, card wiring, "turn off the hotspot first" messages

## How to use / test
- On the Pi: `sudo apt install nftables`. For 5 GHz, set the Wi-Fi country. Then deploy (`deploy-pi` skill).
- In the app: free a Wi-Fi interface (another uplink must be connected), then on its card choose **Set up hotspot**, save, and turn on the switch. Open **Clients** to block or unblock devices.
- Checks: `cd backend && cargo fmt --check && cargo clippy --all-targets -- -D warnings && deploy/build-arm64.sh`; `cd frontend && flutter analyze`. All pass.
- Run the "Hotspot checklist" in `backend/README.md` on hardware.

## Notes
- **Not tested on a Pi yet:**
  - whether brcmfmac or a USB dongle accepts the access-point profile (especially at 5 GHz);
  - whether wpa_supplicant exposes `Stations` (otherwise the ARP fallback is used);
  - whether the transient `nft` unit runs under polkit as root.
- **Deviations from the plan (accepted by the validators):**
  - Enabling a hotspot rolls back if a step fails.
  - Reconcile activates nothing if the firewall fails to load.
  - Disable, delete, get and clients work for an unplugged interface.
  - `GET /hotspot` shows backend errors as `off`/`failed` instead of returning 503.
  - Saving settings doesn't re-activate an enabled hotspot whose interface isn't free; it records the error `interface is not free`.
  - The app's switch can still turn a hotspot **off** when nftables is missing.
  - A 64-hex password is accepted.
  - If `BLE_IFACE` names a hotspot interface, the Pi reports no IP.
- **Known limits:**
  - A blocked client can stay associated, because NetworkManager's AP mode can't kick it off.
  - Over Bluetooth, a **Free** refused because a hotspot is on reads "Connect another interface first", because Bluetooth sends no error message.
  - While a hotspot is active, NetworkManager turns on IPv4 forwarding for the whole Pi. Only hotspot traffic is dropped.
  - The `10.42.k.0/24` subnet can collide if the uplink network uses it too.
- Out of scope: routing hotspot traffic, Bluetooth control of the hotspot, open hotspots, channel and subnet settings, max clients.
- No automated tests (project rule).
