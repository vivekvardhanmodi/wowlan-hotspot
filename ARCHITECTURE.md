# WoWLAN Hotspot: Technical Architecture & System Design Report

**Reference Environment:** Arch Linux (Kernel 6.12+), AMD Ryzen APU, Realtek RTL8822CE PCIe Wi-Fi (`rtw88`), Android Mobile Hotspot.

---

## 1. Executive Summary

This document covers the architectural design, kernel driver interactions, trade-offs, and first-principles debugging behind `wowlan-hotspot`.

The objective of this subsystem is to provide an autonomous, power-efficient Wake-on-WLAN (WoWLAN) experience for a laptop connected to a mobile phone hotspot. It achieves:
1. **Remote On-Demand Wake:** Waking the suspended host from a phone using a Wake-on-WLAN magic packet over Wi-Fi / overlay VPN.
2. **Autonomous AP Loss Transition:** When the user walks away with their phone, the laptop micro-wakes on AP disconnect, confirms link loss, and cleanly re-suspends into hardware network detection (`net-detect`) in under 4 seconds.
3. **Autonomous AP Return Transition & Bag-Cook Guard:** When the hotspot returns, the laptop's Wi-Fi hardware detects the SSID, wakes the host, re-associates via NetworkManager, and re-enters linked sleep. This ensures the laptop is immediately available for remote magic packet wake without remaining awake and overheating inside a backpack.
4. **Zero-Polling Native Event Watcher:** Eliminating 1,200+ process forks per cycle by implementing a compact compiled C helper (`wowlan-watch`) leveraging Linux `epoll`, `inotify`, and Netlink `nl80211` sockets (0.000% idle CPU utilization).

---

## 2. Hardware Realities & Driver Mechanics (Realtek RTL8822CE)

### 2.1 The Linked vs. Unlinked Catch-22

The Realtek `rtw88` driver family configures hardware firmware power states at suspend entry inside `rtw_wow_suspend()` (`drivers/net/wireless/realtek/rtw88/wow.c`). The driver recognizes two mutually exclusive operational modes:
- **`RTW_NET_MGD_LINKED` (Associated):** Configured when the device is actively associated to an Access Point. In this state, the firmware maintains station association, listens to DTIM beacon intervals, monitors for GTK rekeying, listens for Magic Packets (`RTW_WOW_RSN_RX_MAGIC_PKT`), and can trigger wake on deauthentication or AP loss (`RTW_WOW_RSN_DISCONNECT`). **It cannot scan for foreign or reappearing SSIDs.**
- **`RTW_NET_NO_LINK` (Unlinked):** Configured when the device is disconnected. In this state, the driver offloads a Network List Offload (NLO / `net-detect`) table to firmware. The card autonomously sends probe requests every $N$ milliseconds across configured channels and wakes the host upon finding a matching SSID (`RTW_WOW_RSN_RX_NLO`). **It cannot listen for Magic Packets or maintain an IP layer link.**

**The Fundamental Catch-22:**  
The RTL8822CE firmware **cannot transition between these modes while asleep**. If the laptop suspends while connected to a mobile hotspot and the phone walks away, the card remains trapped in `RTW_NET_MGD_LINKED`. When the hotspot disappears, the card detects loss of beacon frames and asserts a PCIe PME interrupt to wake the host.

If userspace does not intercept this wake, the laptop either stays awake until the battery is exhausted or re-suspends into the same broken linked state.

**The Solution:**  
A dual-state micro-wake state machine:
$$\text{SLEEP\_LINKED} \xrightarrow[\text{micro-wake <4s}]{\text{AP Loss}} \text{SLEEP\_PARKED} \xrightarrow[\text{micro-wake}]{\text{AP Return}} \text{SLEEP\_LINKED}$$

---

### 2.2 Deep Power State (LPS Deep) Firmware Hang

During testing, a driver hang was diagnosed: when the hotspot was turned off during sleep, the laptop micro-woke, but subsequent re-connection attempts flapped continuously every 6 seconds:
```text
kernel: wlo1: Connection to AP <bssid> lost
wpa_supplicant: CTRL-EVENT-DISCONNECTED bssid=<bssid> reason=4 locally_generated=1
```

#### Root Cause Analysis
Inspection of early resume dmesg revealed a kernel trace in `rtw88_core`:
```text
kernel: firmware failed to ack driver for leaving Deep Power mode
kernel: WARNING: drivers/net/wireless/realtek/rtw88/ps.c:105 at rtw_power_mode_change+0xda/0x120 [rtw88_core]
kernel: rtw88_8822ce 0000:01:00.0: failed to send h2c command
kernel: rtw88_8822ce 0000:01:00.0: failed to check wow status disabled
kernel: rtw88_8822ce 0000:01:00.0: failed to stop wowlan fw
kernel: rtw88_8822ce 0000:01:00.0: failed to resume for wow -16
```

1. **LPS Deep (Low Power State Deep):** In `rtw88_core`, `disable_lps_deep` defaults to `N`, enabling aggressive hardware power gating during sleep.
2. **Firmware Deadlock:** When waking from AP disconnect, the card's firmware can enter a race condition where it fails to acknowledge the Host-to-Controller (H2C) command requesting exit from Deep PS.
3. **Failed WoWLAN Teardown:** `rtw_wow_stop()` failed with error `-16` (`-EBUSY`), leaving WoWLAN firmware half-torn-down.
4. **Flapping Link:** On reconnect, the MAC layer associated while the hardware TX FIFO was wedged. After 6 seconds of failed frame transmissions, `mac80211` timed out and disconnected with IEEE 802.11 reason code 4 ("Disassociated due to inactivity").

#### The First-Principles Fix
In [`etc/modprobe.d/rtw88-wow.conf`](etc/modprobe.d/rtw88-wow.conf) and dynamically inside the `pre` sleep hook ([`90-wowlan-hotspot`](usr/lib/systemd/system-sleep/90-wowlan-hotspot)):
```text
options rtw88_core debug_mask=0x1000 disable_lps_deep=y
```
Disabling `lps_deep` prevents the hardware from entering the broken deep-sleep state so WoWLAN resume exits cleanly and post-resume Wi-Fi remains stable.

---

## 3. Wake Classification: Firmware Registers vs. Sysfs

To make correct branching decisions upon resuming, the system must determine *why* it woke up:
- Was it a human opening the lid or pressing the power button?
- Was it an incoming Wake-on-WLAN Magic Packet?
- Was it the Wi-Fi card reporting AP departure?
- Was it the Wi-Fi card reporting AP discovery?

### 3.1 Why Sysfs Wakeup Counting Was Discarded
Initially, the system snapshotted `/sys/class/wakeup/wakeup*/event_count` before and after sleep:
- **Deficiency 1:** Systems expose dozens of wakeup nodes in `/sys/class/wakeup/`.
- **Deficiency 2:** When the Wi-Fi card triggers a wake, the PCIe PME IRQ increments the shared PCIe root port or GPIO controller counter. Both a Magic Packet and an AP disconnect wake trigger the exact same IRQ line. Sysfs counters cannot distinguish between a packet you *wanted* to wake up for and an AP loss that should trigger re-suspend.

### 3.2 Reading Firmware Wake Registers via `/dev/kmsg`
When `rtw88_core` has bit 12 set in `debug_mask` (`0x1000` / `RTW_DBG_WOW`), the driver executes `rtw_wow_show_wakeup_reason()` on resume:
```c
reason = rtw_read8(rtwdev, REG_WOWLAN_WAKE_REASON);
switch (reason) {
case RTW_WOW_RSN_RX_DEAUTH:
    rtw_dbg(rtwdev, RTW_DBG_WOW, "WOW: Rx deauth\n"); break;
case RTW_WOW_RSN_DISCONNECT:
    rtw_dbg(rtwdev, RTW_DBG_WOW, "WOW: AP is off\n"); break;
case RTW_WOW_RSN_RX_MAGIC_PKT:
    rtw_dbg(rtwdev, RTW_DBG_WOW, "WOW: Rx magic packet\n"); break;
case RTW_WOW_RSN_RX_NLO:
    rtw_dbg(rtwdev, RTW_DBG_WOW, "Rx NLO\n"); break;
default:
    rtw_warn(rtwdev, "Unknown wakeup reason %x\n", reason); break;
}
```

`cmd_wake_reason()` in [`wowlan-watch.c`](usr/src/wowlan-watch/wowlan-watch.c) opens `/dev/kmsg` non-blocking (falling back to `journalctl -k` if `/dev/kmsg` cannot be opened) and maps these strings with zero fork overhead on root resumes:
- `"WOW: AP is off"` or `"WOW: Rx deauth"` $\rightarrow$ `wifi-disc`
- `"WOW: Rx magic packet"` $\rightarrow$ `wifi-magic`
- `"Rx NLO"` $\rightarrow$ `wifi-nd`
- `"Unknown wakeup reason 0"` $\rightarrow$ `user` (card was not the wake source; ACPI / Power Button / Lid woke the system)

#### Reset Boundary Rationale
`cmd_wake_reason()` resets its accumulator upon encountering `PM: suspend entry` or `PM: suspend-to-idle`. Resetting on `PM: suspend exit` was explicitly avoided because device drivers invoke their resume callbacks *before* the kernel logs `PM: suspend exit`.

---

## 4. The Native Event-Driven C Watcher (`wowlan-watch`)

### 4.1 Process Thrashing Elimination
Early shell prototypes executed over 1,000 external processes per micro-wake cycle (`iw`, `sed`, `dd`, `udevadm`, `cat`, `tr` in polling loops) and suffered from partial `read -N 1` reads of 24-byte `struct input_event` records leaving 23 stale bytes in the pipe.

[`wowlan-watch.c`](usr/src/wowlan-watch/wowlan-watch.c) compiles into a small native binary linked against `libnl-genl-3.0`. It runs a single thread parked in `epoll_wait()`, consuming **0.000% idle CPU**.

### 4.2 Human Activity Discrimination
In `is_human_input_device()`:
1. **Blacklisted Devices:** Excludes synthetic and chassis devices that generate spurious interrupts (`Power Button`, `Sleep Button`, `Lid Switch`, `Video Bus`, `PC Speaker`, `Wireless hotkeys`, `HP WMI`, `HD-Audio`).
2. **Device Capability Verification:** Queries `EVIOCGBIT` to ensure devices possess keys (`KEY_ENTER`, `KEY_SPACE`, `KEY_A`, `BTN_TOUCH`, `BTN_LEFT`), relative axes (`REL_X`, `REL_Y`), or absolute axes (`ABS_X`, `ABS_MT_POSITION_X`).
3. **Event Verification (`check_human_activity`):**
   - Matches `EV_KEY` with `value == 1` (key down / touchpad physical tap).
   - Matches `EV_REL` with `REL_X`, `REL_Y`, `REL_WHEEL` (mouse movement/scroll).
   - Filters out release events (`value == 0`), key repeat (`value == 2`), and chassis noise.

### 4.3 The Carrier Check Dilemma & 2.0-Second Stabilization Window
Inside `cmd_wait_disc()` in [`wowlan-watch.c`](usr/src/wowlan-watch/wowlan-watch.c):

- **Case 1 (Checking carrier immediately at $t=0$ ms):** On a manual wake with an `unknown` reason, the wireless card may still be bringing up its PCIe/PHY link, causing `/sys/class/net/<iface>/carrier` to read `0` for 200–500 ms. Checking immediately would falsely declare a disconnect and re-suspend while the user is logging in.
- **Case 2 (Removing the carrier check entirely):** If the AP disconnected *while the system was asleep*, no Netlink `NL80211_CMD_DISCONNECT` event will arrive after resume. Waiting solely for Netlink would block for the full `DEPART_TIMEOUT` and leave the laptop awake.

**Solution:** A 2.0-second stabilization window:
1. For $0 \le t < 2.0\text{s}$: The watcher listens via `epoll` for Netlink `nl80211` `mlme` events and human input without sampling carrier.
2. At $t \ge 2.0\text{s}$: If the link is still down according to `is_iface_carrier_down()`, it exits `0` (`disconnected`) immediately; otherwise it continues waiting for input, disconnect, or `DEPART_TIMEOUT`.

When the firmware explicitly logs `WOW: AP is off` (`wake_src == "wifi-disc"`), [`resume-handler`](usr/local/lib/wowlan-hotspot/resume-handler) bypasses `wait-disc` entirely and proceeds directly to the `SETTLE_SEC` check.

---

## 5. Closed-Lid & Bag-Cook Guards

### The Hazards
1. **Closed-Lid Phantom Wakes:** Chassis flex or touchpad/keyboard pressure inside a backpack can trigger `user` wakeups or spurious input events while the lid is closed.
2. **Bag-Cook Overheating:** A laptop left awake inside an insulated sleeve after a `net-detect` wake consumes 8W–15W and can rapidly overheat and drain the battery.

### Guard Mechanisms
- **Closed-Lid Guard:** When `/proc/acpi/button/lid/*/state` reports `closed`, [`resume-handler`](usr/local/lib/wowlan-hotspot/resume-handler) does not immediately disarm on `wake_src=user` or input events during settle windows, ensuring bag pressure cannot keep the machine awake.
- **Bag-Cook Guard:** On `net-detect` (`mode=nd`) wakes with an open lid, `resume-handler` watches for human input via `wowlan-watch wait-input $RETURN_IDLE_TIMEOUT`. If no input occurs, it re-suspends immediately using `exec systemctl --no-block suspend` (non-blocking so `wowlan-hotspot-resume.service` exits cleanly before the next sleep cycle begins).

---

## 6. NetworkManager Policy Drop-In

By default, NetworkManager may clear or reset WoWLAN flags on managed Wi-Fi interfaces during sleep transitions. Installing [`etc/NetworkManager/conf.d/wake-on-wlan.conf`](etc/NetworkManager/conf.d/wake-on-wlan.conf):
```ini
[connection]
wifi.wake-on-wlan=magic
```
preserves WoWLAN baseline behavior across connections without editing individual connection profiles.

---

## 7. State Transition Matrix

| Current State | Wake Event | Hardware Log (`/dev/kmsg`) | `wake_src` | Action Taken | Next State |
|---|---|---|---|---|---|
| `SLEEP_LINKED` | Magic Packet | `WOW: Rx magic packet` | `wifi-magic` | Disarm immediately | Awake |
| `SLEEP_LINKED` | Power Button / Lid (open) | `Unknown wakeup reason 0` | `user` | Disarm immediately | Awake |
| `SLEEP_LINKED` | Phantom Wake (lid closed) | `Unknown wakeup reason 0` | `user` | Settle, re-suspend | `SLEEP_LINKED` |
| `SLEEP_LINKED` | Hotspot Disabled | `WOW: AP is off` / `Rx deauth` | `wifi-disc` | Settle `SETTLE_SEC`, re-suspend | `SLEEP_PARKED` |
| `SLEEP_PARKED` | Hotspot Enabled (bag / idle) | `Rx NLO` | `wifi-nd` | Settle `RETURN_IDLE_TIMEOUT`, re-suspend | `SLEEP_LINKED` |
| `SLEEP_PARKED` | Hotspot Enabled (user active) | `Rx NLO` | `wifi-nd` | Human input detected, disarm | Awake |
| `SLEEP_PARKED` | Power Button / Lid (open) | `Unknown wakeup reason 0` | `user` | Disarm immediately | Awake |
