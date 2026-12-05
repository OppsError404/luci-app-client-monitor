# luci-app-client-monitor

Real-time client traffic monitoring for OpenWrt LuCI. Live per-client Rx/Tx rates, 5-minute rolling graphs, bridge/AP detection, and interface rate cards — all rendered in the LuCI web UI with no external services or build tools. The backend is written in ucode and needs no Lua runtime.

**Official upstream repository for the OpenWrt luci-app-client-monitor package.**

---

> **GitHub downloads:** GitHub [dropped support for an older HTTPS security method][1]. Package downloads use `curl` because OpenWrt's built-in `wget` can time out on GitHub release links.

[1]: https://github.blog/changelog/2026-09-15-sha-1-in-https-on-github-sunset "GitHub changelog: SHA-1 in HTTPS on GitHub sunset"

## Installation

### For OpenWrt v25.12 or newer (.apk)

```bash
apk update && \
apk add curl && \
curl -fL -o /tmp/luci-app-client-monitor.apk "https://github.com/OppsError404/luci-app-client-monitor/releases/download/v1.0.0-r4/luci-app-client-monitor-1.0.0-r4.apk" && \
apk add --allow-untrusted /tmp/luci-app-client-monitor.apk && \
rm -f /tmp/luci-app-client-monitor.apk
```

### For OpenWrt v24.10.5 or older (.ipk)

```bash
opkg update && \
opkg install curl && \
curl -fL -o /tmp/luci-app-client-monitor.ipk "https://github.com/OppsError404/luci-app-client-monitor/releases/download/v1.0.0-r4/luci-app-client-monitor_1.0.0-r4.ipk" && \
opkg install /tmp/luci-app-client-monitor.ipk && \
rm -f /tmp/luci-app-client-monitor.ipk
```

After installation, navigate to **Services → Client Monitor** in the LuCI web interface.

## Uninstallation

### For OpenWrt v25.12 or newer (.apk)

```bash
apk del luci-app-client-monitor
```

### For OpenWrt v24.10.5 or older (.ipk)

```bash
opkg remove luci-app-client-monitor
```

---

## Features

`luci-app-client-monitor` provides a live, real-time view of every device connected to your router — their traffic rates, signal strength, and network topology — rendered entirely inside the LuCI web UI with no external services or build tools. It uses nftables bridge-family counters for per-MAC byte accounting, auto-discovers Wi-Fi, LAN, and bridge/AP clients, and runs an on-demand collector daemon that costs zero CPU when nobody is viewing the page.

### Live Client Monitoring

- **Real-time Rx/Tx rates** per client with configurable polling (1, 2, or 5 seconds, or Off)
- **5-minute rolling traffic graphs** — canvas-based, no Chart.js or CDN dependencies
- **Wi-Fi clients** grouped by band (2.4 GHz, 5 GHz, 6 GHz) with signal strength
- **Smart ESSID aggregation** — combines multiple APs sharing the same SSID into one card
- **LAN port monitoring** — physical Ethernet port activity with carrier detection
- **Bridge/AP detection** — shows devices behind bridges and access points as sub-clients
- **Interface rate cards** — WAN, LAN combined, wireless combined, VPN, smart ESSID
- **Device-type hint badges** — bridge, sub-AP, NAT gateway, router OUI, ethernet issue

### Data Collection

- **nftables bridge-family counting** — per-MAC byte counters in the `cm_monitor` table
- **Ucode collector** — reads `/proc/net/arp`, `/proc/net/dev`, and sysfs directly; batches nft commands into single `nft -f` calls
- **Bounded lookups** — ubus reads run in short-lived child processes with a timeout, so a hung lookup cannot stall a collection
- **Multi-source client discovery** — bridge FDB, ARP/neigh table, DHCP leases, wireless associations, UCI static hosts, `/etc/hosts`
- **Boot-local registry** — client identities (hostname, IP, port) cached in private RAM state
- **Short-key JSON protocol** (v3.0) — minimal wire size for low-bandwidth polling

### Daemon Architecture

- **Ucode backend** — an rpcd plugin at `/usr/share/rpcd/ucode/client_monitor.uc` and shared modules in `/usr/share/ucode/luci/client_monitor/`
- **No Lua or shell dispatcher** — the previous Lua collector and shell RPC path are gone; `/usr/libexec/client-monitor-*.uc` handle collection, AP discovery and service actions
- **On-demand collector daemon** — started by rpcd when the first client polls; auto-exits after 60 s of inactivity
- **No resident collector when idle** — the on-demand process exits after quiet time
- **Atomic file writes** — the collector publishes `snapshot.json` by rename to prevent partial reads
- **Protected runtime** — serialized collection, AP publication and refresh state in `/tmp/client-monitor-native/`

### Frontend

- **Vanilla JavaScript** — no frameworks, no build step, no bundler
- **Responsive layout** — separate mobile and desktop views with CSS breakpoint at 980 px
- **Canvas graph renderer** — hover tooltips, pinned values, touch support, fade animations
- **IP/MAC toggle** — click any client to switch between IP and MAC display
- **Unit selection** — switch between MB/s and Mbps under Settings
- **Force refresh** — bypass all caches and re-discover from scratch
- **Compressed assets** — CSS/JS gzipped in package, decompressed to RAM at boot

---

## Usage

### Web Interface

Navigate to **Services → Client Monitor** in the LuCI menu.

The interface shows:

- **Interface rate cards** — WAN, LAN combined, wireless combined, VPN tunnels, smart ESSID
- **Wi-Fi clients** — grouped by access point and band, with signal percentage and live rates
- **LAN clients** — one card per physical Ethernet port with carrier status
- **Bridge/AP clients** — devices detected behind bridges and access points

### Controls

| Control | Description |
|---------|-------------|
| **Settings → Polling Rate** | Refresh rate: 1 s, 2 s (default), 5 s, or Off |
| **Settings → Unit** | Choose MB/s or Mbps |
| **Force refresh** | Bypass cache and re-discover all clients |
| **Card expand** | Click any client card to see totals and sub-clients |
| **IP/MAC toggle** | Click any client's IP/MAC field to switch display |

### Service Commands

```bash
/etc/init.d/client_monitor start       # Start service (decompress assets, AP discovery)
/etc/init.d/client_monitor stop         # Stop service and kill collector daemon
/etc/init.d/client_monitor restart      # Restart service
/etc/init.d/client_monitor enable       # Enable at boot
/etc/init.d/client_monitor disable      # Disable at boot
/etc/init.d/client_monitor status       # Show full service status
```

---

## Configuration

No package-owned UCI configuration file is required. The collector auto-discovers
bridges, LAN ports and access points. Volatile state resets on reboot. The former
`/tmp/client_monitor/` is not a native input; do not copy its files into the new
runtime directory. `/etc/client-monitor-native/` holds activation and recovery
state, not traffic history.

To force a full re-discovery:

```bash
# Via web UI: click the Refresh button
# From an authorized local shell:
ubus call client_monitor force_refresh '{}'
```

---

## Dependencies

These are the dependencies declared by the current source tree. The package manager resolves dependencies for the release you install.

### Required packages

| Package | Purpose |
|---------|---------|
| `luci-base` | LuCI web framework and JavaScript APIs |
| `rpcd-mod-ucode` | Loads the package's ucode RPC plugin |
| `ucode` | Runs the collector, RPC backend, and service helpers |
| `ucode-mod-fs` | Filesystem access for collection, caching, and assets |
| `ucode-mod-ubus` | Access to OpenWrt services over ubus |
| `ucode-mod-uci` | Reads OpenWrt configuration |
| `uclient-fetch` | Downloads the latest GitHub release for the update check |
| `ca-bundle` | Certificate bundle for the HTTPS update check |

### Optional packages

| Package | Purpose |
|---------|---------|
| `nftables-json`, `kmod-nft-bridge` | Per-MAC bridge accounting. `firewall4` normally provides the JSON CLI. |
| `ip-bridge` | VLAN-aware FDB details when the kernel's binary FDB is not enough |
| `iw` | Wireless interface details during AP discovery |

---

## URLs

```
/cgi-bin/luci/admin/services/client_monitor          # Web UI
/ubus  →  client_monitor.get_data                     # JSON data (ubus)
/ubus  →  client_monitor.force_refresh                # Clear cache (ubus)
/ubus  →  client_monitor.update_check                 # Latest GitHub release (ubus)
```
---

## Notes

- Without bridge-family nft support, the page still uses available interface and station counters. Offloaded frames need not traverse these nft hooks. An unmarked legacy `cm_monitor` table is left untouched.
- The collector daemon is **on-demand only** — it starts when a browser opens the page and stops after 60 s of no polling.
- The backend is ucode only. rpcd loads `client_monitor.uc`, so `rpcd-mod-ucode` is required and `luci-lib-base` is not.
- The update check downloads the latest GitHub release over HTTPS with `uclient-fetch`. Without internet access it reports an error and never blocks client polling.
- Runtime snapshots, counters and identity caches are rebuilt after reboot.
- Static assets (JS/CSS) are shipped gzip-compressed and decompressed to `/tmp` at boot to minimize flash storage.
- `/usr/bin/ap_monitor` supports `manual`, `discover`, `test` and `hotplug <action> <interface>`. Its native AP cache is `/tmp/client-monitor-native/current-aps.json`.
- The v3.0 RPC accepts a numeric `get_data.interval`; numeric strings are rejected. `force_refresh` acknowledges a queued generation, which is complete when a snapshot carries that generation or a later one.
- The frontend uses a short-key JSON protocol (v3.0) to minimize payload size on low-bandwidth links.

---

## Screenshots

### Core Interface Layout
<img src="screenshots/header_area.png" width="880"
     alt="OpenWrt LuCI Client Monitor interface header with rate cards">

### Advanced Client Tracking
<img src="screenshots/bridge_clients.png" width="880"
     alt="OpenWrt LuCI client monitor bridge and access point client discovery">

### Mobile Responsive Layout
<img src="screenshots/mobile_view.jpg" width="380"
     alt="OpenWrt LuCI client monitor mobile layout">

---

## License

MIT license.

## Support

Report issues with:
- OpenWrt version and hardware
- Network topology description (bridges, APs, VLANs)

## See Also
* [luci-app-dashboard](https://github.com/OppsError404/luci-app-dashboard) - Realtime system monitoring dashboard and vnStat backup manager.
