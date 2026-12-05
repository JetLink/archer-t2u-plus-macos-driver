# Archer T2U Plus macOS driver (RTL8821AU)

**JetLink's experimental network integration** builds on [Ian Kong's original driver](https://github.com/Slooquie/archer-t2u-plus-macos-driver)
at [7ce3ba3](https://github.com/Slooquie/archer-t2u-plus-macos-driver/commit/7ce3ba3bf33bd89e5a588526d1f822672b7dc53a).
The driver and these changes use the [BSD 2-Clause license](LICENSE). See [NOTICE](NOTICE) for the
FreeBSD and OpenBSD credits and separate Realtek firmware terms. Firmware is not included.

## What changed in this version

Upstream already supported two IPv4 /1 routes with `--default-route`, but the daemon only logged
DHCP DNS servers. With [internet mode](#experimental-ipv4-internet-mode) enabled, the daemon now

- Publishes temporary IPv4 and DNS entries for the tunnel under one SystemConfiguration service ID.
  Lease renewal updates or removes DNS. Losing the lease or changing address, mask or gateway triggers
  reconnection. Closing the session releases its entries.
- Tracks routes it added and checks the interface before removal. If it cannot verify ownership,
  it leaves cleanup to macOS when the tunnel closes.
- Mirrors manual HTTP and HTTPS proxies and bypass rules from a single enabled Wi-Fi service,
  even with its radio off. This applies to **every network** the daemon joins in this mode.
  Review the saved proxy before enabling it. Credentials and PAC scripts are excluded.
  Loopback addresses bypass the proxy. The daemon checks for changes about every five seconds.

The default installation remains local-only. The driver does not write global DNS preferences or
set VPN match domains. See the [Russian setup and verification guide](docs/NETWORK.md).

### Compatibility observed on one Mac

On an Apple Silicon Mac with an Archer T2U Plus (`2357:0120`), the initial DNS build was selected
as the primary IPv4 service. System name resolution, IPv4 reachability, HTTPS by hostname (HTTP 200)
and removal of temporary service state after disconnect were observed. The user reported that
OpenVPN Connect connected and that application access worked after the proxy update.

These observations do not establish VPN split-DNS selection, full-tunnel compatibility, long-term
stability or recovery across sleep. Verify resolver policy before looking up private names.
A release build and all seven test suites passed on macOS 27.2.1 (arm64).
The [standalone tests](tools/run_tests.sh) simulate network changes without touching live routes or DNS.

## Original driver overview

An unofficial, open-source macOS driver for the **TP-Link Archer T2U Plus** and other Realtek **RTL8821AU** USB Wi-Fi
adapters (USB ID `2357:0120`), for Macs with Apple Silicon on current macOS. It needs no kernel extension, no system
extension, no Apple entitlement, and no change to SIP or startup security.

TP-Link only offers a Mac driver for macOS 10.15 and earlier, and it does not load on current macOS. A proper DriverKit
driver would need entitlements that Apple grants case by case. This project works from a normal process instead: it
talks to the adapter over USB itself and implements the Wi-Fi station in software.

**Status: experimental.** It works on the one adapter it was developed with, on macOS 27 with an Apple Silicon Mac.
Everything else is untested. Read [What this is not](#what-this-is-not) and [Security](#security) before installing.

## Does my adapter work?

| Adapter | Chip | USB ID | Tested on | Result |
| --- | --- | --- | --- | --- |
| TP-Link Archer T2U Plus | RTL8821AU | `2357:0120` | macOS 27, Apple Silicon | Works (the development adapter) |
| Other RTL8821AU or RTL8811AU adapters | same family | other IDs | not tested | Unverified (see [Requirements](#requirements)) |

macOS itself lists the adapter only as "802.11ac WLAN Adapter". After building (below), `rtlctl info` prints its USB vendor and
product ID (`vid=2357 pid=0120` for the Archer T2U Plus).

**macOS versions.** Developed and tested on macOS 27 only. The package builds for macOS 13 or later, but Ventura (13), Sonoma
(14), Sequoia (15), Tahoe (26) and Intel Macs have not been tried. If you try one, please open an issue with your macOS
version, Mac model and USB product ID. Omit serial numbers, private addresses and raw logs.

## What it does

- Scans, joins and stays connected to **WPA2-PSK** networks on 2.4 GHz and 5 GHz (channels 36 to 165, up to 80 MHz).
- Rejoins by itself after the network disappears and returns, and after the adapter is unplugged and plugged back in (both
  tested). Every connection attempt starts from a fresh chip initialisation, which is also how sleep and wake are handled,
  but that path has had little testing. The service runs only while the adapter is plugged in.
- Shows up as its own network interface (`utunN`) that carries the joined network's subnet. **It never sets a default
  route** unless you install with the opt-in `--default-route` option, so your built-in Wi-Fi keeps the internet.
- A small menu bar app lists networks, joins them, forgets them and shows status.

The use case it was built for: join a device's own Wi-Fi (a robot, an IoT gadget, a hotspot) with the adapter while the
Mac stays online through its built-in Wi-Fi.

The menu bar menu looks like this (text version, example network names):

```
Connected to HomeNet-5G
5 GHz ch 149  ·  -58 dBm  ·  192.168.43.12  ·  utun4
-------------------------------------------
Networks
  ✓ HomeNet-5G          saved
    FTC-2025-RC
    CoffeeShop Guest    (open networks are not supported)
-------------------------------------------
Scan for Networks
Disconnect
Join Other Network...
Forget Network  ▸
-------------------------------------------
Auto-Join                ✓
Open at Login
View Log...
About Dongle Wi-Fi
Quit
```

## What this is not

- **It is not a native Wi-Fi interface.** macOS does not let third-party code register a real Wi-Fi interface, so the
  adapter does not appear in System Settings > Wi-Fi or in the system Wi-Fi menu. In the default local-only mode,
  apps can bind to its interface or talk to addresses on its subnet.
- **It is not a certified or signed driver.** The service is a root launch daemon.
- It does not do WPA3, enterprise (802.1X), open networks, or IPv6 yet.
- Throughput is tens of Mbit/s, not the adapter's rated speed (one spatial stream over USB 2.0, userspace packet handling).

## Security

Read this before installing. The background service runs as **root** and parses frames received over the air from
anyone nearby, in userspace Swift. Do not use it on a machine where that risk is not acceptable. Saved networks are
stored as derived keys (the 32 byte WPA2 pairwise master key, never the passphrase) in a root-only file, but that key
is enough to join the network. The control socket is readable and writable by root and the `admin` group. See
[SECURITY.md](SECURITY.md).

Radio rules are your responsibility. The driver does not transmit on DFS channels (52 to 144) until it has heard the
access point's own beacon there, and scans on them passively, but it does not enforce regional channel or power limits.

## Requirements

- An RTL8821AU adapter with USB ID `2357:0120`. Other RTL8821AU adapters are unverified. Device IDs are
  hard-coded in `Sources/RTL8821AU/Chip.swift`, `Sources/rtlctl/ServiceModel.swift` (it also builds the launchd
  USB-attach rule from them) and `Sources/DongleWiFi/DonglePresence.swift`.
- macOS 13 or later to build (developed and tested on macOS 27, Apple Silicon; Intel untested).
- The Xcode command line tools with Swift 5.9 or later.
- `curl`, `uudecode` and `shasum` (all part of macOS) to fetch the firmware.

## Build and install

```sh
git clone https://github.com/JetLink/archer-t2u-plus-macos-driver
cd archer-t2u-plus-macos-driver

tools/fetch_firmware.sh            # downloads the Realtek firmware from FreeBSD, verifies its checksum
swift build -c release
tools/build_app.sh                 # builds build/DongleWiFi.app (ad hoc signed)

sudo .build/release/rtlctl install # installs the launch daemon, the firmware and the saved-network store
cp -R build/DongleWiFi.app /Applications/
open /Applications/DongleWiFi.app
```

Click the icon in the menu bar, choose a network, and type its password once. Tick **Open at Login** if you want the app
to come back after a restart. The password is turned into a key inside the app, and only the key is sent to the service.

Installed locations:

| Piece | Location |
| --- | --- |
| Launch daemon | `/Library/LaunchDaemons/com.rtl8821au.wifid.plist` |
| Service program | `/usr/local/libexec/rtl8821au/rtlctl` |
| Firmware and its licence | `/usr/local/share/rtl8821au/` |
| Saved networks (keys, root only) | `/Library/Application Support/rtl8821au/networks.json` |
| Log | `/var/log/rtl8821au.log` |
| Control socket | `/var/run/rtl8821au.sock` |

### Experimental IPv4 internet mode

For a fresh installation use `sudo .build/release/rtlctl install --ssid "YOUR_SSID" --default-route`
in place of the install command above. The daemon publishes temporary per-service DHCP IPv4 and DNS state
and installs two IPv4 half-default routes. It also mirrors the current location’s manual Wi-Fi HTTP/HTTPS
proxy settings and bypass list, adding loopback exceptions for local tools. See [proxy update and rollback](docs/NETWORK.md#proxy). The option applies to all networks selected by this daemon.
Without it the service leaves system DNS and the primary connection alone. IPv6 is outside the tunnel.
For an existing installation see [binary update, rollback and hardware checks](docs/NETWORK.md).
System reachability and OpenVPN split DNS need verification on your Mac before relying on this mode.

### Stop, start, remove

```sh
sudo launchctl bootout system/com.rtl8821au.wifid                                 # stop and release the adapter
sudo launchctl bootstrap system /Library/LaunchDaemons/com.rtl8821au.wifid.plist   # start again
/usr/local/libexec/rtl8821au/rtlctl status                                         # state and log tail
sudo /usr/local/libexec/rtl8821au/rtlctl uninstall                                 # remove the service and its files
```

The development commands (`rtlctl scan`, `speedtest`, `sniff`, ...) need the adapter to themselves, so stop the service
first, or send it `{"cmd":"pause"}` with `tools/ctl_client.py`.

## Performance

Measured on one adapter, 5 GHz, 1 stream, 80 MHz, with a test server on the same network
(`tools/bulk_server.py`, `rtlctl speedtest --bulk`):

| Signal | Upload | Download |
| --- | --- | --- |
| about -58 dBm | 41 to 44 Mbit/s | 36 to 41 Mbit/s |
| about -69 dBm | 30 to 36 Mbit/s | 15 to 56 Mbit/s (very variable) |

On a 2.4 GHz 802.11n 20 MHz network at -21 dBm, ADB transfers measured 33 Mbit/s up and 23 Mbit/s down. Results swing a lot
with signal; the same setup gave 5 to 44 Mbit/s over a day as the adapter's position changed. Compare settings only inside
one run.

How it gets there: automatic rate selection from the chip's per-frame transmit reports, A-MPDU aggregation (checked once
per access point with a ping burst, and switched off for that network if aggregated bursts do worse), queued asynchronous
USB, and IQ calibration run by the chip's firmware after joining. Details and the measurements behind them are in
[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

## Using the command line tool

`rtlctl` is the bring-up and debugging tool and also contains the service. `rtlctl` with no arguments prints all commands.
Useful ones: `info`, `scan [--band 5|2|all]`, `status`, and `speedtest --ssid NAME` after `savekey --ssid NAME` (saves a derived
key under `~/.config/rtl8821au/`, never the passphrase).

## Tests

```sh
tools/run_tests.sh            # six standalone suites: WPA2, TKIP, IPv4 stack, rate control, frames, service model
tools/test_app.sh             # builds the menu bar app and tests it against a mock daemon (never touches the adapter)
```

The suites need no hardware, no root and no network. Hardware behaviour was checked by hand against real access points;
there is no automated hardware test.

## How it works, in one paragraph

The library (`Sources/RTL8821AU`) talks to the chip with IOUSBHost from a normal process: it powers the chip on, downloads the
8051 firmware, programs the MAC, baseband and RF, and then implements an 802.11 station in software (scan,
authenticate, associate, the WPA2 four-way handshake, CCMP and TKIP, Block Ack, DHCP, ARP, ICMP). The root service
(`rtlctl daemon`) keeps a connection up and bridges a `utun` interface to the Wi-Fi link. The menu bar app is a client of the
service's control socket. The chip initialisation is a port of FreeBSD's `rtwn` driver.

## Contributing

Bug reports are welcome. Please include `rtlctl info` output, the relevant part of `/var/log/rtl8821au.log`, and your macOS
version. **Remove network names, MAC addresses and IP addresses you do not want public** before pasting logs. Pull requests that
add other RTL8821AU or RTL8812AU adapters, WPA3, or more access point test results are especially useful.

## Licence and credits

BSD 2-Clause, see [LICENSE](LICENSE). The chip bring-up is a port of the FreeBSD `rtwn` driver and keeps its authors' notices, see
[NOTICE](NOTICE). The Realtek firmware is **not** in this repository: `tools/fetch_firmware.sh` downloads it from FreeBSD's
source tree. Its licence forbids reverse engineering and requires the notice to travel with any copy, so do not commit it.

Realtek, TP-Link, Apple and macOS are trademarks of their owners. This project is not affiliated with or endorsed by them.
