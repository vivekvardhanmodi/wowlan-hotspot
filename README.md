# WoWLAN Mobile Hotspot Manager

An autonomous, event-driven Wake-on-WLAN (WoWLAN) state machine and power management system for Linux laptops connected to a mobile phone hotspot.

It enables remote wake via Wake-on-WLAN magic packets, automatically transitions between linked sleep and hardware network detection (`net-detect`) when your phone leaves and returns, and includes a **Bag-Cook Guard** so your laptop never stays awake overheating inside a backpack.

---

## The Problem It Solves

Many Wi-Fi chipsets (such as Realtek RTL8822CE `rtw88`) cannot transition between linked sleep and unlinked scanning in firmware while the host is asleep:
- **In Linked Mode (`RTW_NET_MGD_LINKED`):** The card listens for Magic Packets and can wake on AP disconnect, but *cannot* scan for networks if the AP disappears.
- **In Unlinked Mode (`RTW_NET_NO_LINK`):** The card runs hardware `net-detect` to watch for an SSID, but *cannot* listen for Magic Packets or maintain an association.

If you suspend while connected to a mobile hotspot and walk away, standard Linux either stays disconnected permanently when you return, or wakes on AP loss and stays awake in your bag until the battery drains.

`wowlan-hotspot` solves this with a stateful micro-wake lifecycle backed by a lightweight native C watcher (`wowlan-watch`) using `epoll`, `inotify`, and Netlink `nl80211`.

---

## State Machine Lifecycle

```
                   +---------------------------------------------+
                   |  Associated to <HOTSPOT_SSID> & Suspended   |
                   |  State: SLEEP_LINKED (mode=linked)          |
                   |  Triggers: disconnect | magic-packet        |
                   +----------------------+----------------------+
                                          |
                +-------------------------+-------------------------+
                |                                                   |
       [Hotspot Turns Off / User Leaves]                   [Magic Packet Sent]
                |                                                   |
                v                                                   v
   +---------------------------+                           +-----------------+
   | Micro-Wake:               |                           | Host Wakes Up   |
   | Hardware detects AP loss  |                           | Disarms         |
   | Settles 3s for user input |                           | Stays Awake     |
   | Re-suspends into PARKED   |                           | (SSH ready)     |
   +------------+--------------+                           +-----------------+
                |
                v
   +---------------------------------------------+
   |  Disconnected & Suspended                   |
   |  State: SLEEP_PARKED (mode=nd)              |
   |  Trigger: net-detect (SSID = HOTSPOT_SSID)  |
   |  Hardware scans at 0% host CPU              |
   +--------------------+------------------------+
                        |
            [Hotspot Returns / User Enters Range]
                        |
                        v
   +---------------------------------------------+
   | Micro-Wake:                                 |
   | Hardware detects <HOTSPOT_SSID>             |
   | Re-associates via NetworkManager            |
   | Bag-Cook Guard watches for user presence    |
   | Re-suspends into SLEEP_LINKED               |
   +--------------------+------------------------+
                        |
                        +---> (Returns to SLEEP_LINKED, ready for remote wake)
```

---

## Requirements & Compatibility

- **OS / Init:** Linux with `systemd` (`systemd-sleep`, `systemd-run`)
- **Wireless tools & build deps:** `iw`, `gcc`, `make`, `pkg-config`, `libnl-genl-3.0` (`libnl` development headers)
- **Wi-Fi Hardware / Driver:** Your wireless PHY must support `disconnect`, `magic-packet`, and `net-detect` WoWLAN triggers. Check with:
  ```bash
  iw phy phy0 info | sed -n '/WoWLAN support/,/software interface modes/p'
  ```
- **Driver notes:**
  - **Realtek `rtw88` (e.g., RTL8822CE):** Includes an optional `modprobe.d` drop-in (`debug_mask=0x1000 disable_lps_deep=y`) for fast wake-reason classification via `/dev/kmsg` and to prevent `-EBUSY` firmware hangs after disconnect wakes.
  - **Other `nl80211` drivers:** Wake-reason fast-path classification from `rtw88` kernel logs falls back gracefully to `nl80211` Netlink disconnect detection, `operstate` checks, and `evdev` input monitoring.
- **NetworkManager (optional):** Includes a `conf.d` drop-in (`wifi.wake-on-wlan=magic`) so NetworkManager does not reset WoWLAN triggers across sleep cycles.

---

## Quick Start Installation

### 1. Install Dependencies

- **Arch Linux:**
  ```bash
  sudo pacman -S base-devel pkgconf libnl iw
  ```
- **Debian / Ubuntu:**
  ```bash
  sudo apt install build-essential pkg-config libnl-genl-3-dev iw
  ```
- **Fedora:**
  ```bash
  sudo dnf install gcc make pkgconf-pkg-config libnl3-devel iw
  ```

### 2. Clone and Install

```bash
git clone https://github.com/vivekvardhanmodi/wowlan-hotspot.git
cd wowlan-hotspot
sudo ./install.sh
```

`install.sh` will:
1. Detect your wireless interface/PHY and verify WoWLAN trigger support.
2. Prompt for your mobile hotspot SSID (or accept `--ssid "MyPhone"`).
3. Auto-detect whether `rtw88_core`, an ELAN i2c touchpad, and NetworkManager are present.
4. Compile `wowlan-watch` and install the sleep hook, resume handler, and config files.

#### Non-Interactive / Custom Install Options

```bash
sudo ./install.sh --yes --ssid "MyPhoneHotspot"
```

Useful flags:
- `--ssid <SSID>` — Exact hotspot SSID to track
- `--iface <IFACE>` / `--phy <PHY>` — Override `auto` wireless interface/PHY detection
- `--rtw88` / `--no-rtw88` — Force or skip `/etc/modprobe.d/rtw88-wow.conf`
- `--touchpad` / `--no-touchpad` — Force or skip `/etc/udev/rules.d/91-touchpad-sleep.rules`
- `--no-nm` — Skip `/etc/NetworkManager/conf.d/wake-on-wlan.conf`
- `--stow` — Configure `etc/wowlan-hotspot.conf` in-repo and deploy via GNU Stow

#### Manual Build (`make`) or GNU Stow

```bash
# Build and run unit/integration tests
make test

# Manual system install (preserves existing /etc/wowlan-hotspot.conf)
sudo make install
```

For GNU Stow dotfiles setups:
```bash
cp etc/wowlan-hotspot.conf.example etc/wowlan-hotspot.conf
$EDITOR etc/wowlan-hotspot.conf   # set HOTSPOT_SSID
make
sudo stow -d .. -t / -R wowlan-hotspot
```

---

## Configuration (`/etc/wowlan-hotspot.conf`)

| Setting | Default | Description |
|---|---|---|
| `HOTSPOT_SSID` | `""` | Exact SSID of your mobile hotspot to track (required; script stays inert if empty) |
| `IFACE` | `"auto"` | Wireless interface name (e.g. `wlo1`, `wlan0`) or `"auto"` |
| `PHY` | `"auto"` | Wireless PHY name (e.g. `phy0`) or `"auto"` |
| `ND_INTERVAL_MS` | `5000` | Hardware scan interval in milliseconds during parked `net-detect` sleep |
| `BASELINE_TRIGGERS` | `"magic-packet"` | WoWLAN triggers restored on resume (`""` disables WoWLAN on resume) |
| `DEPART_TIMEOUT` | `45` | Max seconds to wait for link drop when wake reason is `unknown` |
| `SETTLE_SEC` | `3` | Grace window (seconds) watching for user input before re-suspending |
| `RETURN_IDLE_TIMEOUT` | `30` | Bag-cook guard timeout (seconds) after `net-detect` wake before re-suspending |
| `PHANTOM_IDLE_TIMEOUT` | `5` | Settle window (seconds) after a closed-lid phantom wake before re-suspending |
| `ENABLE_RTW_WOW_DBG` | `1` | Enables `0x1000` (`RTW_DBG_WOW`) and `disable_lps_deep=Y` when `rtw88_core` is loaded |
| `ENABLE_PM_DBG_MSGS` | `1` | Sets `/sys/power/pm_debug_messages=1` (needed for per-cycle `/dev/kmsg` reset boundaries when `no_console_suspend` is enabled) |

> **Tip:** Make sure your hotspot connection in NetworkManager has `autoconnect=true` and a higher `connection.autoconnect-priority` than public fallback networks so your laptop immediately re-associates on `net-detect` wakes.

---

## Remote Wake Companion Script (`contrib/wake-laptop`)

An optional client helper (`contrib/wake-laptop`) is included for waking your laptop from another machine or Android phone (via Termux):

```bash
./contrib/wake-laptop --mac aa:bb:cc:dd:ee:ff --ssh my-laptop
```

You can also store defaults in `~/.config/wowlan-hotspot/wake-laptop.conf`:
```bash
MAC="aa:bb:cc:dd:ee:ff"
SSH_HOST="my-laptop"
TIMEOUT=30
```

---

## Verification & Troubleshooting

### Check Logs
```bash
journalctl -b 0 -t wowlan-hotspot -n 50 --no-pager
journalctl -b 0 -u wowlan-hotspot-resume -n 50 --no-pager
```

### Inspect Hardware Wake Triggers
```bash
iw phy phy0 wowlan show
```

### Test Native Helper
```bash
/usr/local/bin/wowlan-watch wake-reason
# Outputs: wifi-disc | wifi-magic | wifi-nd | user | unknown
```

---

## Uninstall

```bash
sudo ./install.sh --uninstall
# Or remove /etc/wowlan-hotspot.conf as well:
sudo ./install.sh --uninstall --purge
```

---

## Architecture & License

- Deep dive into kernel driver mechanics, race conditions, and design trade-offs: [ARCHITECTURE.md](ARCHITECTURE.md)
- Licensed under the [MIT License](LICENSE).
