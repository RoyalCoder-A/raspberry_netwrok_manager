# Raspberry Pi Network Manager

## What is this?

It turns a Raspberry Pi into a small network box that you control from an Android app, without SSH or config files. From your phone you can switch the Pi's Wi-Fi networks, run a hotspot, connect OpenVPN tunnels and choose which devices' traffic goes through which VPN.

**Examples of what you can do:**
- **Share a VPN with devices on a hotspot.** The Pi opens its own Wi-Fi network, and everything that joins it (a TV, a console, a laptop) goes to the internet through your VPN. The kill switch keeps that traffic off the normal connection while the VPN is down.
- **Travel router.** The Pi joins the hotel or office Wi-Fi with one interface and runs your private hotspot on a second one (for example a USB Wi-Fi dongle), with its traffic going through a VPN.
- **Send your LAN's internet through a VPN.** Devices that use the Pi as their gateway reach the internet through a tunnel, while their local traffic stays local.
- **Route the Pi itself through a VPN.** Use it as a VPN-connected box on your network, optionally through an HTTP proxy.

**How it works:** there are two parts.
- **The backend** (`rpi-netmgr`) is a service on the Pi. It drives NetworkManager, OpenVPN, nftables and systemd, and the app can undo everything it changed with one reset.
- **The Android app** finds the Pi over **Bluetooth**. After you enter the Pi's PIN, it gets the Pi's IP address and an access token, and also sets up Wi-Fi when the Pi isn't on a network yet. Everything else goes over **HTTP on your local network**.

## Quick start

1. **Prepare the Pi.** Flash a **64-bit Raspberry Pi OS** (Bookworm or later), for example with Raspberry Pi Imager. Connect the Pi to your network (Ethernet, or Wi-Fi set up in the Imager) and enable SSH.
2. **Install the backend.** On the Pi, run:
   ```sh
   curl -fsSL https://raw.githubusercontent.com/RoyalCoder-A/raspberry_netwrok_manager/main/install.sh | sudo bash
   ```
   **Write down the BLE PIN** it prints. Read it again later with `sudo grep BLE_PIN /etc/rpi-netmgr.env`.
3. **Install the app.** On your Android phone, download `rpi-netmgr-app-vX.Y.Z.apk` from the [latest release](https://github.com/RoyalCoder-A/raspberry_netwrok_manager/releases/latest) and install it (allow installs from unknown sources when Android asks).
4. **Add the Pi.** Near the Pi, open the app, tap **Add Pi**, choose your Pi (listed by its hostname) and **Save**. Then tap **Manage**, accept the **Pair?** prompt and enter the PIN. The dashboard opens.
5. **Try something.** Tap **Add VPN** and upload an `.ovpn` file, then connect it. Or, if the Pi has a second link (Ethernet, or a USB Wi-Fi dongle), **Free** one Wi-Fi interface and turn on a **Hotspot** on it.

The sections below have the details: options for the installer, updating and uninstalling, troubleshooting and security.

## Features

- **Wi-Fi per interface**: scan and switch networks separately on each Wi-Fi interface (`wlan0`, a USB dongle `wlan1`, …). A failed switch goes back to the previous network on its own. When the Pi isn't on any network yet, the app does this over Bluetooth.
- **Free an interface**: keep a Wi-Fi interface disconnected for other uses (for example a hotspot) while the Pi stays online through another interface. **Use again** gives it back to normal use.
- **Hotspot**: a WPA2 access point on a free interface (SSID, password, 2.4 or 5 GHz, hidden). It is local only: clients get their own subnet and reach only the Pi, unless a policy route lets them out. You can see the client list and block or unblock clients.
- **OpenVPN**: upload `.ovpn` configs and connect several at once, optionally through an HTTP proxy (with Basic auth). A tunnel never becomes the default gateway and never changes DNS on its own.
- **Policy routes**: an ordered list of "these sources → these destinations via a VPN, an uplink, or blocked" rules. Sources: This Pi, one or all hotspots, a local network, or a CIDR. Destinations: Internet, a local network, or a CIDR. Each route has an optional kill switch and DNS redirect.
- **Reset Pi**: reverts what the app changed (routes, hotspots, VPNs, freed interfaces, Wi-Fi networks joined through the app, forwarding settings). You choose the categories.
- **Bluetooth discovery**: the app finds Pis nearby by their hostname. Access is unlocked with a PIN, and the app then gets the Pi's IP address and an API token.

## Requirements

- A Raspberry Pi with a **64-bit** Raspberry Pi OS or Debian (`uname -m` prints `aarch64`).
- **systemd** and `apt-get`.
- **NetworkManager** active (the default on Raspberry Pi OS Bookworm and later). Check with `systemctl is-active NetworkManager`.
- **Bluetooth** on the Pi, for adding it to the app.
- An **Android** phone for the app (there is no iOS build).
- Internet access on the Pi during the install.

The installer installs these packages with `apt-get`: `network-manager openvpn nftables iproute2 procps bluez curl ca-certificates`.

## Install

On the Pi:

```sh
curl -fsSL https://raw.githubusercontent.com/RoyalCoder-A/raspberry_netwrok_manager/main/install.sh | sudo bash
```

The installer:
1. installs the packages above and checks that NetworkManager is active;
2. downloads the latest release from GitHub and checks it against the release's `SHA256SUMS`;
3. installs the service `rpi-netmgr` and starts it;
4. checks that it answers on `http://127.0.0.1:8080/api/v1/health`, and goes back to the previous version if it doesn't.

On the first install it creates `/etc/rpi-netmgr.env` with a random 8-digit **BLE PIN** and prints it once. **Write it down**: the app asks for it. To read it again later:

```sh
sudo grep BLE_PIN /etc/rpi-netmgr.env
```

### Inspect before running

If you'd rather read the script before running it as root:

```sh
curl -fsSL -o install.sh https://raw.githubusercontent.com/RoyalCoder-A/raspberry_netwrok_manager/main/install.sh
less install.sh
sudo bash install.sh
```

Each release also has its own copy of `install.sh`, covered by that release's `SHA256SUMS`:

```sh
curl -fsSLO https://github.com/RoyalCoder-A/raspberry_netwrok_manager/releases/download/vX.Y.Z/install.sh
curl -fsSLO https://github.com/RoyalCoder-A/raspberry_netwrok_manager/releases/download/vX.Y.Z/SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
```

All options below work the same way with a downloaded copy (`sudo bash install.sh --update`, …).

## Update

```sh
curl -fsSL https://raw.githubusercontent.com/RoyalCoder-A/raspberry_netwrok_manager/main/install.sh | sudo bash -s -- --update
```

This needs an existing install. It installs the latest release. If that is already installed, it says so and changes nothing. Your settings, the PIN, the API token and everything you set up in the app are kept. The last 3 releases stay on the Pi.

## Install a specific version

```sh
curl -fsSL https://raw.githubusercontent.com/RoyalCoder-A/raspberry_netwrok_manager/main/install.sh | sudo bash -s -- --version vX.Y.Z
```

Replace `vX.Y.Z` with a tag from the [Releases page](https://github.com/RoyalCoder-A/raspberry_netwrok_manager/releases), for example `v1.0.0`. This works for a first install and on an installed Pi, including going back to an older version. Add `--update` to make sure it only runs on a Pi that already has it installed:

```sh
curl -fsSL https://raw.githubusercontent.com/RoyalCoder-A/raspberry_netwrok_manager/main/install.sh | sudo bash -s -- --update --version vX.Y.Z
```

## Uninstall

```sh
curl -fsSL https://raw.githubusercontent.com/RoyalCoder-A/raspberry_netwrok_manager/main/install.sh | sudo bash -s -- --uninstall
```

It asks for confirmation on your terminal (this also works with the `curl … |` one-liner); anything but `y` cancels without changing anything. Pass `--yes` to skip the question, or when there's no terminal (e.g. inside a script or a non-interactive `ssh host '…'`):

```sh
curl -fsSL https://raw.githubusercontent.com/RoyalCoder-A/raspberry_netwrok_manager/main/install.sh | sudo bash -s -- --uninstall --yes
```

The uninstall:
1. stops the service;
2. **resets** what the app changed: policy routes, hotspots, VPN tunnels and configs, freed interfaces, Wi-Fi networks joined through the app, and the forwarding settings (if their original values are known);
3. removes the service, `/opt/rpi-netmgr`, `/var/lib/rpi-netmgr` (API token, VPN configs, hotspot and route settings), `/etc/rpi-netmgr.env` (the PIN) and `/run/rpi-netmgr`;
4. removes the development deploy helper (`/usr/local/sbin/rpi-netmgr-install`, its sudoers rule and `/etc/rpi-netmgr-deploy.conf`) if they exist.

**Kept:**
- the installed packages (the installer prints which ones it installed; remove them with `apt-get` if you want);
- the **Wi-Fi network the Pi is using right now**, so a headless Pi stays reachable;
- Wi-Fi and wired profiles you made outside the app;
- Bluetooth pairings. Remove them on the Pi with `bluetoothctl devices` and `bluetoothctl remove <MAC>`, and "forget" the Pi on the phone.

## The app

The app is **Android only**. It supports ARM phones and tablets only (32-bit `armeabi-v7a` and 64-bit `arm64-v8a`), which covers practically all Android phones. x86 and x86_64 devices (some Chromebooks, emulators) are not supported; the APK won't install there.

1. On the phone, open the [latest release](https://github.com/RoyalCoder-A/raspberry_netwrok_manager/releases/latest) and download `rpi-netmgr-app-vX.Y.Z.apk`.
2. Open the file. Android asks you to allow installs from this source (your browser or file manager); allow it, then install.
3. Updates: install the newer APK over the old one. Your saved Pis are kept.

## First steps

1. Install the backend on the Pi (see [Install](#install)) and note the PIN.
2. In the app, tap **Add Pi**. Allow the Bluetooth (and, when asked, location) permissions. Nearby Pis appear by their hostname.
3. Tap your Pi, give it a name and tap **Save**.
4. Tap **Manage**. Accept the system **Pair?** prompt, then enter the PIN. The app stores it, so you only enter it once.
5. The dashboard shows the Pi's IP, version and one card per network interface. From here:
   - **Wi-Fi**: change the network of an interface, **Free** it, or **Use again**.
   - **Hotspot**: set it up on a free interface and turn it on; open **Clients** to block devices.
   - **VPN**: **Add VPN**, pick an `.ovpn` file, optionally **Connect through an HTTP proxy**, then connect.
   - **Routes**: **Add route** to send, for example, your hotspot's traffic to the Internet through a VPN with the kill switch on.
   - **⋮ → Reset Pi…** to undo changes.

The phone must be on the same network as the Pi (or on its hotspot) for everything except Wi-Fi setup, which also works over Bluetooth.

## Troubleshooting

- **Is the service running?**
  ```sh
  systemctl status rpi-netmgr
  sudo journalctl -u rpi-netmgr -n 100 --no-pager
  ```
- **Does the API answer?** On the Pi: `curl http://127.0.0.1:8080/api/v1/health`. From another device on the LAN: `curl http://<pi-ip>:8080/api/v1/health`. It should return `{"name":"rpi-netmgr","version":"…"}`. If it works on the Pi but not from the phone, check that both are on the same network and that no firewall blocks port 8080.
- **"NetworkManager is not active"**: the installer stops here on purpose and never changes the network stack itself, because that could cut off your SSH session. Use Raspberry Pi OS Bookworm or later, or switch to NetworkManager yourself (on Raspberry Pi OS: `sudo raspi-config` → Advanced Options → Network Config → NetworkManager), preferably with a keyboard and screen or over Ethernet. Then run the installer again. Check with `systemctl is-active NetworkManager` and `nmcli device status` (the Wi-Fi interfaces must not be `unmanaged`).
- **Checksum failure**: the download didn't match the release's `SHA256SUMS`, and nothing was installed. Run the installer again. If it keeps failing, check the Pi's clock, any proxy between the Pi and GitHub, and the release's assets.
- **The app doesn't find the Pi**: check `systemctl status bluetooth` and `sudo rfkill unblock bluetooth` on the Pi, and keep the phone close. The BLE part retries every 30 s, and the journal shows why it failed.
- **Pairing fails after you "forgot" the Pi on the phone**: the Pi still has the old pairing. Run `bluetoothctl devices Paired` and `bluetoothctl remove <phone-addr>` on the Pi, then try again. See [`backend/README.md`](backend/README.md#troubleshooting-phone-cant-re-pair-after-deleting-its-bond).
- **Wrong PIN or locked out**: after 5 wrong PINs the phone is locked out for a minute (longer each time). Read the right one with `sudo grep BLE_PIN /etc/rpi-netmgr.env`.
- **A VPN or hotspot fails**: `journalctl -u rpi-netmgr-vpn<id>` or `journalctl -u rpi-netmgr-hotspot-fw`. A 5 GHz hotspot needs a Wi-Fi country (`sudo raspi-config` → Localisation → WLAN Country).

## Security notes

- **HTTP on the LAN with a bearer token.** The API listens on port 8080 on all interfaces, over plain HTTP (no TLS). Every route except `/health` needs the API token. The token, Wi-Fi passwords and uploaded VPN configs travel unencrypted on the local network. Use it on a network you trust, and never forward port 8080 from the internet.
- **The token** is created on first start in `/var/lib/rpi-netmgr/api-token`. The app gets it over Bluetooth after the PIN. To rotate it: `sudo systemctl stop rpi-netmgr`, delete the file, `sudo systemctl start rpi-netmgr`. The app fetches the new one by itself.
- **The BLE PIN** gates access over Bluetooth. Pairing is "Just Works" (encrypted, but without protection against an active attacker in radio range during the first pairing). Wrong PINs lead to lockouts. Keep the PIN private; it is only stored in `/etc/rpi-netmgr.env` (root only, mode 0600) and on your phone.
- **The service runs as root and controls networking.** Anyone with the token can change the Pi's Wi-Fi, hotspots, VPNs and routes, and can reset them. The service runs with no extra capabilities and a hardened systemd unit; the privileged work is done by NetworkManager and systemd.

## Development

- Backend (Rust): build, configuration, API, Bluetooth contract and internals are described in [`backend/README.md`](backend/README.md).
- Deploy a development build from your machine to a Pi over SSH: `backend/deploy/deploy.sh <user>@<host>` (see [Deploy to a Pi](backend/README.md#deploy-to-a-pi)). It uses the same layout as `install.sh`, so both work on the same Pi.
- App (Flutter): [`frontend/README.md`](frontend/README.md). `cd frontend && flutter analyze && flutter run`.
- Publishing a release: [`docs/RELEASING.md`](docs/RELEASING.md).

## License

[MIT](LICENSE)

The fonts bundled with the app (`frontend/assets/fonts/*.ttf`) and the design files (`design/fonts/*.woff2`) are not under MIT: they are licensed under the [SIL Open Font License 1.1](https://openfontlicense.org). Chakra Petch: [`frontend/assets/fonts/OFL-ChakraPetch.txt`](frontend/assets/fonts/OFL-ChakraPetch.txt). IBM Plex Sans and IBM Plex Mono: [`frontend/assets/fonts/OFL-IBMPlex.txt`](frontend/assets/fonts/OFL-IBMPlex.txt).
