#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
HOOK="$REPO_DIR/usr/lib/systemd/system-sleep/90-wowlan-hotspot"
HANDLER="$REPO_DIR/usr/local/lib/wowlan-hotspot/resume-handler"
WATCH_BIN="$REPO_DIR/usr/local/bin/wowlan-watch"

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf 'PASS: %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1" >&2; }

assert_eq() {
  local got="$1" expected="$2" msg="$3"
  if [ "$got" = "$expected" ]; then
    pass "$msg"
  else
    fail "$msg (expected '$expected', got '$got')"
  fi
}

assert_file() {
  local path="$1" msg="$2"
  if [ -e "$path" ]; then
    pass "$msg"
  else
    fail "$msg (missing $path)"
  fi
}

assert_no_file() {
  local path="$1" msg="$2"
  if [ ! -e "$path" ]; then
    pass "$msg"
  else
    fail "$msg (unexpected file $path)"
  fi
}

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# --- 1. Native binary CLI checks ---
"$WATCH_BIN" --help >/dev/null && pass "wowlan-watch --help exits 0" || fail "wowlan-watch --help"

set +e
"$WATCH_BIN" wait-input -1 >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] && pass "wowlan-watch rejects negative timeout" || fail "wowlan-watch accepted negative timeout"

mkdir -p "$TMP_DIR/empty_input"
set +e
out=$(WOWLAN_INPUT_DIR="$TMP_DIR/empty_input" "$WATCH_BIN" wait-input 0 2>/dev/null)
rc=$?
set -e
assert_eq "$rc" "1" "wowlan-watch wait-input 0 returns timeout (1) without hanging"
assert_eq "$out" "timeout" "wowlan-watch wait-input 0 prints timeout"

set +e
"$WATCH_BIN" wait-disc "../bad" 1 >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -ne 0 ] && pass "wowlan-watch wait-disc rejects path traversal iface" || fail "wowlan-watch accepted bad iface"

# --- Setup mock environment for shell scripts ---
MOCK_BIN="$TMP_DIR/bin"
mkdir -p "$MOCK_BIN"

cat <<'EOF' > "$MOCK_BIN/logger"
#!/bin/sh
echo "LOG: $*" >> "${MOCK_LOG:?}"
EOF
chmod +x "$MOCK_BIN/logger"

cat <<'EOF' > "$MOCK_BIN/iw"
#!/bin/sh
printf 'IW:' >> "${MOCK_IW_CALLS:?}"
for a in "$@"; do
  printf ' [%s]' "$a" >> "${MOCK_IW_CALLS:?}"
done
printf '\n' >> "${MOCK_IW_CALLS:?}"
if [ "$1" = "dev" ] && [ "$3" = "link" ]; then
  if [ -n "${MOCK_SSID:-}" ]; then
    echo "Connected to 00:11:22:33:44:55 (on $2)"
    echo "	SSID: ${MOCK_SSID}"
  else
    echo "Not connected."
  fi
  exit 0
fi
if [ "${MOCK_IW_FAIL:-0}" = "1" ] && [ "$3" = "wowlan" ] && [ "$4" = "enable" ]; then
  exit 1
fi
if [ "$3" = "wowlan" ] && [ "$4" = "show" ]; then
  echo "WoWLAN is enabled:"
fi
exit 0
EOF
chmod +x "$MOCK_BIN/iw"

cat <<'EOF' > "$MOCK_BIN/systemctl"
#!/bin/sh
echo "SYSTEMCTL: $*" >> "${MOCK_SYSTEMCTL_CALLS:?}"
exit 0
EOF
chmod +x "$MOCK_BIN/systemctl"

cat <<'EOF' > "$MOCK_BIN/systemd-run"
#!/bin/sh
echo "SYSTEMD_RUN: $*" >> "${MOCK_SYSTEMCTL_CALLS:?}"
exit 0
EOF
chmod +x "$MOCK_BIN/systemd-run"

cat <<'EOF' > "$MOCK_BIN/wowlan-watch"
#!/bin/sh
case "$1" in
  wake-reason) echo "${MOCK_WAKE_REASON:-unknown}"; exit 0 ;;
  wait-disc)   exit "${MOCK_WAIT_DISC_RC:-0}" ;;
  wait-input)  exit "${MOCK_WAIT_INPUT_RC:-1}" ;;
  *)           exit 1 ;;
esac
EOF
chmod +x "$MOCK_BIN/wowlan-watch"

export PATH="$MOCK_BIN:$PATH"

setup_sys_root() {
  local sys="$TMP_DIR/sys"
  rm -rf "$sys"
  mkdir -p "$sys/class/net/wlp2s0/wireless" \
           "$sys/class/net/wlp2s0/phy80211" \
           "$sys/module/rtw88_core/parameters" \
           "$sys/power" \
           "$sys/bus/i2c/devices/i2c-ELAN1234/power"
  echo "phy3" > "$sys/class/net/wlp2s0/phy80211/name"
  echo "up" > "$sys/class/net/wlp2s0/operstate"
  echo "0x0" > "$sys/module/rtw88_core/parameters/debug_mask"
  echo "N" > "$sys/module/rtw88_core/parameters/disable_lps_deep"
  echo "0" > "$sys/power/pm_debug_messages"
  echo "enabled" > "$sys/bus/i2c/devices/i2c-ELAN1234/power/wakeup"
  echo "$sys"
}

# --- 2. 90-wowlan-hotspot tests ---
SYS_ROOT=$(setup_sys_root)
export WOWLAN_SYS_ROOT="$SYS_ROOT"
export WOWLAN_RUN="$TMP_DIR/run"
export WOWLAN_CONF="$TMP_DIR/wowlan.conf"
export MOCK_LOG="$TMP_DIR/log.txt"
export MOCK_IW_CALLS="$TMP_DIR/iw.txt"
export MOCK_SYSTEMCTL_CALLS="$TMP_DIR/systemctl.txt"

reset_state() {
  rm -rf "$WOWLAN_RUN" "$MOCK_LOG" "$MOCK_IW_CALLS" "$MOCK_SYSTEMCTL_CALLS"
  mkdir -p "$WOWLAN_RUN"
  : > "$MOCK_LOG"
  : > "$MOCK_IW_CALLS"
  : > "$MOCK_SYSTEMCTL_CALLS"
}

# Test empty SSID does NOT arm
reset_state
cat <<'EOF' > "$WOWLAN_CONF"
HOTSPOT_SSID=""
IFACE="auto"
PHY="auto"
EOF
MOCK_SSID="" bash "$HOOK" pre suspend
assert_no_file "$WOWLAN_RUN/armed" "empty HOTSPOT_SSID does not arm"
assert_no_file "$WOWLAN_RUN/mode" "empty HOTSPOT_SSID writes no mode"

# Test hibernate ignored
reset_state
cat <<'EOF' > "$WOWLAN_CONF"
HOTSPOT_SSID="Test's Phone"
IFACE="auto"
PHY="auto"
EOF
MOCK_SSID="Test's Phone" bash "$HOOK" pre hibernate
assert_no_file "$WOWLAN_RUN/armed" "hibernate is ignored"

# Test suspend-then-hibernate with auto-detect and SSID with spaces/apostrophe
reset_state
MOCK_SSID="Test's Phone" bash "$HOOK" pre suspend-then-hibernate
assert_file "$WOWLAN_RUN/armed" "suspend-then-hibernate arms when SSID matches"
assert_eq "$(cat "$WOWLAN_RUN/mode")" "linked" "mode is set to linked"
assert_eq "$(cat "$SYS_ROOT/module/rtw88_core/parameters/debug_mask")" "0x1000" "rtw88 debug_mask bit set"
assert_eq "$(cat "$SYS_ROOT/module/rtw88_core/parameters/disable_lps_deep")" "Y" "rtw88 disable_lps_deep enabled"
assert_eq "$(cat "$SYS_ROOT/bus/i2c/devices/i2c-ELAN1234/power/wakeup")" "disabled" "ELAN touchpad wakeup disabled"
grep -q 'IW: \[phy\] \[phy3\] \[wowlan\] \[enable\] \[disconnect\] \[magic-packet\]' "$MOCK_IW_CALLS" \
  && pass "auto-resolved phy3 for linked enable" || fail "auto-resolved phy3 failed"

# Test iw failure does NOT leave stale armed/mode
reset_state
MOCK_SSID="Test's Phone" MOCK_IW_FAIL=1 bash "$HOOK" pre suspend
assert_no_file "$WOWLAN_RUN/armed" "iw failure does not arm"
assert_no_file "$WOWLAN_RUN/mode" "iw failure writes no mode"

# Test armed + disconnected transitions to net-detect with quoted SSID
reset_state
: > "$WOWLAN_RUN/armed"
MOCK_SSID="" bash "$HOOK" pre suspend
assert_eq "$(cat "$WOWLAN_RUN/mode")" "nd" "armed+disconnected enters nd mode"
grep -q "IW: \[phy\] \[phy3\] \[wowlan\] \[enable\] \[net-detect\] \[interval\] \[5000\] \[matches\] \[ssid\] \[Test's Phone\]" "$MOCK_IW_CALLS" \
  && pass "net-detect preserves SSID with spaces and apostrophe" || fail "net-detect SSID quoting failed"

# Test post restores baseline and starts resume-handler
: > "$MOCK_IW_CALLS"
: > "$MOCK_SYSTEMCTL_CALLS"
WOWLAN_RESUME_HANDLER="$HANDLER" bash "$HOOK" post suspend
assert_no_file "$WOWLAN_RUN/mode" "post clears mode file"
grep -q 'IW: \[phy\] \[phy3\] \[wowlan\] \[enable\] \[magic-packet\]' "$MOCK_IW_CALLS" \
  && pass "post restores baseline magic-packet" || fail "post baseline restore failed"
grep -q "SYSTEMD_RUN: --no-block --collect --unit=wowlan-hotspot-resume $HANDLER nd" "$MOCK_SYSTEMCTL_CALLS" \
  && pass "post launches resume-handler with mode=nd" || fail "post systemd-run launch failed"

# Test BASELINE_TRIGGERS="" disables wowlan on post
reset_state
echo "linked" > "$WOWLAN_RUN/mode"
cat <<'EOF' > "$WOWLAN_CONF"
HOTSPOT_SSID="MyPhone"
IFACE="auto"
PHY="auto"
BASELINE_TRIGGERS=""
EOF
bash "$HOOK" post suspend
grep -q 'IW: \[phy\] \[phy3\] \[wowlan\] \[disable\]' "$MOCK_IW_CALLS" \
  && pass "empty BASELINE_TRIGGERS disables wowlan on post" || fail "empty BASELINE_TRIGGERS failed"

# --- 3. resume-handler state machine tests ---
export WOWLAN_WATCH="$MOCK_BIN/wowlan-watch"
export WOWLAN_LID_DIR="$TMP_DIR/lid"
mkdir -p "$WOWLAN_LID_DIR/LID0"

cat <<'EOF' > "$WOWLAN_CONF"
HOTSPOT_SSID="MyPhone"
IFACE="auto"
PHY="auto"
DEPART_TIMEOUT=1
SETTLE_SEC=0
RETURN_IDLE_TIMEOUT=0
PHANTOM_IDLE_TIMEOUT=0
EOF

run_handler() {
  local mode="$1" lid="$2" wake="$3" disc_rc="${4:-0}" input_rc="${5:-1}"
  : > "$WOWLAN_RUN/armed"
  : > "$MOCK_LOG"
  : > "$MOCK_SYSTEMCTL_CALLS"
  echo "state:      $lid" > "$WOWLAN_LID_DIR/LID0/state"
  MOCK_WAKE_REASON="$wake" MOCK_WAIT_DISC_RC="$disc_rc" MOCK_WAIT_INPUT_RC="$input_rc" \
    bash "$HANDLER" "$mode"
}

# Magic packet disarms immediately
run_handler linked open wifi-magic
assert_no_file "$WOWLAN_RUN/armed" "wifi-magic disarms"
assert_eq "$(wc -l < "$MOCK_SYSTEMCTL_CALLS")" "0" "wifi-magic does not suspend"

# User wake with open lid disarms immediately
run_handler linked open user
assert_no_file "$WOWLAN_RUN/armed" "user + lid open disarms"
assert_eq "$(wc -l < "$MOCK_SYSTEMCTL_CALLS")" "0" "user + lid open does not suspend"

# User wake with closed lid re-suspends (phantom wake guard)
run_handler linked closed user
assert_file "$WOWLAN_RUN/armed" "user + lid closed stays armed"
grep -q "SYSTEMCTL: --no-block suspend" "$MOCK_SYSTEMCTL_CALLS" \
  && pass "user + lid closed calls systemctl --no-block suspend" || fail "user + lid closed did not suspend"

# Firmware-confirmed wifi-disc with closed lid bypasses wait-disc and re-suspends
run_handler linked closed wifi-disc
assert_file "$WOWLAN_RUN/armed" "wifi-disc + lid closed stays armed"
grep -q "SYSTEMCTL: --no-block suspend" "$MOCK_SYSTEMCTL_CALLS" \
  && pass "wifi-disc re-suspends into parked mode" || fail "wifi-disc did not suspend"

# Unknown wake while linked + user input during wait-disc disarms
run_handler linked open unknown 2 1
assert_no_file "$WOWLAN_RUN/armed" "wait-disc=2 disarms"
assert_eq "$(wc -l < "$MOCK_SYSTEMCTL_CALLS")" "0" "wait-disc=2 does not suspend"

# Unknown wake in nd + operstate down + lid open disarms
echo "down" > "$SYS_ROOT/class/net/wlp2s0/operstate"
run_handler nd open unknown
assert_no_file "$WOWLAN_RUN/armed" "nd unknown + operstate down + lid open disarms"
echo "up" > "$SYS_ROOT/class/net/wlp2s0/operstate"

# Bag-cook guard: nd + wifi-nd + lid open + no input -> re-suspends
cat <<'EOF' > "$WOWLAN_CONF"
HOTSPOT_SSID="MyPhone"
IFACE="auto"
PHY="auto"
DEPART_TIMEOUT=1
SETTLE_SEC=0
RETURN_IDLE_TIMEOUT=1
PHANTOM_IDLE_TIMEOUT=0
EOF
run_handler nd open wifi-nd 0 1
grep -q "SYSTEMCTL: --no-block suspend" "$MOCK_SYSTEMCTL_CALLS" \
  && pass "bag-cook guard re-suspends when no input" || fail "bag-cook guard did not suspend"

# Bag-cook guard: nd + wifi-nd + lid open + user input -> disarms
run_handler nd open wifi-nd 0 0
assert_no_file "$WOWLAN_RUN/armed" "bag-cook guard disarms on user input"
assert_eq "$(wc -l < "$MOCK_SYSTEMCTL_CALLS")" "0" "bag-cook guard stays awake on user input"

# Closed-lid settle aborts and disarms if user opens lid during sleep
: > "$WOWLAN_RUN/armed"
: > "$MOCK_LOG"
: > "$MOCK_SYSTEMCTL_CALLS"
echo "state:      closed" > "$WOWLAN_LID_DIR/LID0/state"
(
  sleep 0.2
  echo "state:      open" > "$WOWLAN_LID_DIR/LID0/state"
) &
lid_pid=$!
MOCK_WAKE_REASON="wifi-nd" bash "$HANDLER" nd
wait "$lid_pid"
assert_no_file "$WOWLAN_RUN/armed" "opening lid during closed-lid settle disarms"
assert_eq "$(wc -l < "$MOCK_SYSTEMCTL_CALLS")" "0" "opening lid during settle prevents suspend"

# --- 4. install.sh staging test (--destdir) ---
STAGE="$TMP_DIR/stage"
"$REPO_DIR/install.sh" \
  --destdir "$STAGE" \
  --yes \
  --ssid "Test's Phone \$1" \
  --rtw88 \
  --touchpad >/dev/null

assert_file "$STAGE/usr/local/bin/wowlan-watch" "install.sh installs wowlan-watch"
assert_file "$STAGE/usr/local/lib/wowlan-hotspot/resume-handler" "install.sh installs resume-handler"
assert_file "$STAGE/usr/lib/systemd/system-sleep/90-wowlan-hotspot" "install.sh installs sleep hook"
assert_file "$STAGE/etc/modprobe.d/rtw88-wow.conf" "install.sh installs rtw88 modprobe conf"
assert_file "$STAGE/etc/udev/rules.d/91-touchpad-sleep.rules" "install.sh installs touchpad udev rule"
assert_file "$STAGE/etc/wowlan-hotspot.conf" "install.sh installs config"

parsed_ssid=$(bash -c '. "$1" && printf "%s" "$HOTSPOT_SSID"' _ "$STAGE/etc/wowlan-hotspot.conf")
assert_eq "$parsed_ssid" "Test's Phone \$1" "install.sh quotes SSID safely without shell expansion"

"$REPO_DIR/install.sh" --destdir "$STAGE" --uninstall >/dev/null
assert_no_file "$STAGE/usr/local/bin/wowlan-watch" "uninstall removes binary"
assert_file "$STAGE/etc/wowlan-hotspot.conf" "uninstall preserves user config by default"

"$REPO_DIR/install.sh" --destdir "$STAGE" --uninstall --purge >/dev/null
assert_no_file "$STAGE/etc/wowlan-hotspot.conf" "uninstall --purge removes config"

# Stow ignore check (temp target)
if command -v stow >/dev/null 2>&1; then
  STOW_STAGE="$TMP_DIR/stow_stage"
  mkdir -p "$STOW_STAGE/usr/local/bin" "$STOW_STAGE/etc"
  stow -d "$(dirname "$REPO_DIR")" -t "$STOW_STAGE" -S "$(basename "$REPO_DIR")"
  assert_no_file "$STOW_STAGE/Makefile" "stow ignores Makefile"
  assert_no_file "$STOW_STAGE/install.sh" "stow ignores install.sh"
  assert_no_file "$STOW_STAGE/usr/src" "stow ignores usr/src"
  assert_file "$STOW_STAGE/usr/local/bin/wowlan-watch" "stow links wowlan-watch"
  stow -d "$(dirname "$REPO_DIR")" -t "$STOW_STAGE" -D "$(basename "$REPO_DIR")"
fi

echo ""
echo "Summary: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
