#!/usr/bin/env bash
set -euo pipefail

ORIG_ARGS=("$@")
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

SSID=""
IFACE_ARG=""
PHY_ARG=""
NON_INTERACTIVE=0
USE_STOW=0
UNINSTALL=0
PURGE=0
DESTDIR=""
SYS_ROOT="/sys"

OPT_RTW88="auto"
OPT_TOUCHPAD="auto"
OPT_NM="auto"

usage() {
  cat <<'EOF'
Usage: sudo ./install.sh [OPTIONS]

Install and configure wowlan-hotspot.

Options:
  --ssid <SSID>        Hotspot SSID to track (prompts if omitted interactively)
  --iface <IFACE>      Wireless interface name or "auto" (default: auto)
  --phy <PHY>          Wireless PHY name or "auto" (default: auto)
  -y, --yes            Non-interactive mode (accept auto-detected defaults)
  --stow               Deploy via GNU Stow from parent directory instead of copying
  --rtw88              Force install Realtek rtw88 modprobe config
  --no-rtw88           Skip Realtek rtw88 modprobe config
  --touchpad           Force install ELAN touchpad wakeup udev rule
  --no-touchpad        Skip ELAN touchpad wakeup udev rule
  --no-nm              Skip NetworkManager wake-on-wlan drop-in
  --destdir <DIR>      Install into staging root DIR (for packaging/testing)
  --uninstall          Remove installed files
  --purge              With --uninstall, also remove /etc/wowlan-hotspot.conf
  -h, --help           Show this help message
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --ssid)        SSID="${2:?--ssid requires a value}"; shift 2 ;;
    --ssid=*)      SSID="${1#*=}"; shift ;;
    --iface)       IFACE_ARG="${2:?--iface requires a value}"; shift 2 ;;
    --iface=*)     IFACE_ARG="${1#*=}"; shift ;;
    --phy)         PHY_ARG="${2:?--phy requires a value}"; shift 2 ;;
    --phy=*)       PHY_ARG="${1#*=}"; shift ;;
    -y|--yes)      NON_INTERACTIVE=1; shift ;;
    --stow)        USE_STOW=1; shift ;;
    --rtw88)       OPT_RTW88=1; shift ;;
    --no-rtw88)    OPT_RTW88=0; shift ;;
    --touchpad)    OPT_TOUCHPAD=1; shift ;;
    --no-touchpad) OPT_TOUCHPAD=0; shift ;;
    --no-nm)       OPT_NM=0; shift ;;
    --destdir)     DESTDIR="${2:?--destdir requires a value}"; shift 2 ;;
    --destdir=*)   DESTDIR="${1#*=}"; shift ;;
    --uninstall)   UNINSTALL=1; shift ;;
    --purge)       PURGE=1; shift ;;
    -h|--help)     usage; exit 0 ;;
    *)             echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

require_root() {
  if [ -z "$DESTDIR" ] && [ "$(id -u)" -ne 0 ]; then
    echo "Error: root privileges required to install to system directories." >&2
    echo "Run with: sudo $0 ${ORIG_ARGS[*]}" >&2
    exit 1
  fi
}

shell_quote() {
  local s="$1"
  s="${s//\'/\'\\\'\'}"
  printf "'%s'" "$s"
}

set_conf_var() {
  local file="$1" key="$2" val="$3"
  local quoted line updated=0 tmp
  quoted=$(shell_quote "$val")
  tmp=$(mktemp)
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" =~ ^[[:space:]]*"$key"= ]]; then
      printf '%s=%s\n' "$key" "$quoted"
      updated=1
    else
      printf '%s\n' "$line"
    fi
  done < "$file" > "$tmp"
  if [ "$updated" -eq 0 ]; then
    printf '%s=%s\n' "$key" "$quoted" >> "$tmp"
  fi
  chmod 0644 "$tmp"
  mv "$tmp" "$file"
}

detect_wifi() {
  local d iface_dir
  DETECTED_IFACE=""
  DETECTED_PHY=""
  for d in "$SYS_ROOT"/class/net/*/wireless; do
    [ -d "$d" ] || continue
    iface_dir="${d%/wireless}"
    DETECTED_IFACE="${iface_dir##*/}"
    break
  done
  if [ -n "$DETECTED_IFACE" ] && [ -r "$SYS_ROOT/class/net/$DETECTED_IFACE/phy80211/name" ]; then
    read -r DETECTED_PHY < "$SYS_ROOT/class/net/$DETECTED_IFACE/phy80211/name" 2>/dev/null || true
  fi
}

check_deps() {
  local missing=()
  for cmd in gcc make pkg-config iw; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    echo "Error: missing required tools: ${missing[*]}" >&2
    echo "Install build/wireless dependencies first:" >&2
    echo "  Arch Linux:    sudo pacman -S base-devel pkgconf libnl iw" >&2
    echo "  Debian/Ubuntu: sudo apt install build-essential pkg-config libnl-genl-3-dev iw" >&2
    echo "  Fedora:        sudo dnf install gcc make pkgconf-pkg-config libnl3-devel iw" >&2
    exit 1
  fi
  if ! pkg-config --exists libnl-genl-3.0; then
    echo "Error: libnl-genl-3.0 development headers not found." >&2
    echo "  Arch Linux:    sudo pacman -S libnl" >&2
    echo "  Debian/Ubuntu: sudo apt install libnl-genl-3-dev" >&2
    echo "  Fedora:        sudo dnf install libnl3-devel" >&2
    exit 1
  fi
  if [ "$USE_STOW" -eq 1 ] && ! command -v stow >/dev/null 2>&1; then
    echo "Error: --stow requested, but GNU Stow is not installed." >&2
    exit 1
  fi
}

check_wowlan_caps() {
  local phy="$1"
  [ -n "$phy" ] || return 0
  local info
  info=$(iw phy "$phy" info 2>/dev/null || true)
  if [ -z "$info" ]; then
    echo "Warning: could not query capabilities for $phy via iw."
    return 0
  fi

  local missing_caps=()
  echo "$info" | grep -q "wake up on disconnect" || missing_caps+=("disconnect")
  echo "$info" | grep -q "wake up on magic packet" || missing_caps+=("magic-packet")
  echo "$info" | grep -q "wake up on network detection" || missing_caps+=("net-detect")

  if [ "${#missing_caps[@]}" -eq 0 ]; then
    echo "[ok] $phy supports all required WoWLAN triggers (disconnect, magic-packet, net-detect)"
  else
    echo "[warn] $phy does not report WoWLAN support for: ${missing_caps[*]}"
    echo "       wowlan-hotspot requires disconnect, magic-packet, and net-detect for full functionality."
  fi
}

if [ "$UNINSTALL" -eq 1 ]; then
  require_root "$@"
  if [ "$USE_STOW" -eq 1 ]; then
    stow -d "$(dirname "$SCRIPT_DIR")" -t "${DESTDIR:-/}" -D "$(basename "$SCRIPT_DIR")"
    rm -rf "${DESTDIR}/run/wowlan-hotspot"
  else
    make DESTDIR="$DESTDIR" PURGE="$PURGE" uninstall
  fi
  echo "Uninstalled wowlan-hotspot."
  if [ "$PURGE" -eq 0 ] && [ -e "${DESTDIR}/etc/wowlan-hotspot.conf" ]; then
    echo "Note: ${DESTDIR}/etc/wowlan-hotspot.conf was preserved (use --purge to remove)."
  fi
  exit 0
fi

require_root "$@"
check_deps
detect_wifi

echo "=== wowlan-hotspot installer ==="
if [ -n "$DETECTED_IFACE" ]; then
  echo "Detected wireless interface: $DETECTED_IFACE (${DETECTED_PHY:-unknown phy})"
  check_wowlan_caps "${PHY_ARG:-$DETECTED_PHY}"
else
  echo "[warn] No wireless interface detected under $SYS_ROOT/class/net/*/wireless"
fi

if [ "$USE_STOW" -eq 1 ]; then
  if [ "$OPT_RTW88" = "0" ] || [ "$OPT_TOUCHPAD" = "0" ] || [ "$OPT_NM" = "0" ]; then
    echo "[warn] --stow symlinks all etc/ files; --no-rtw88, --no-touchpad, and --no-nm do not skip stowed drop-ins."
  fi
  OPT_RTW88=1
  OPT_TOUCHPAD=1
  OPT_NM=1
fi

if [ "$OPT_RTW88" = "auto" ]; then
  if [ -d "$SYS_ROOT/module/rtw88_core" ] || modinfo rtw88_core >/dev/null 2>&1; then
    OPT_RTW88=1
  else
    OPT_RTW88=0
  fi
fi

if [ "$OPT_TOUCHPAD" = "auto" ]; then
  if compgen -G "$SYS_ROOT/bus/i2c/devices/i2c-ELAN*" >/dev/null 2>&1; then
    OPT_TOUCHPAD=1
  else
    OPT_TOUCHPAD=0
  fi
fi

if [ "$OPT_NM" = "auto" ]; then
  if command -v nmcli >/dev/null 2>&1 || [ -d /etc/NetworkManager ]; then
    OPT_NM=1
  else
    OPT_NM=0
  fi
fi

if [ "$USE_STOW" -eq 1 ]; then
  CONF_TARGET="$SCRIPT_DIR/etc/wowlan-hotspot.conf"
else
  CONF_TARGET="${DESTDIR}/etc/wowlan-hotspot.conf"
fi

EXISTING_SSID=""
if [ -r "$CONF_TARGET" ]; then
  EXISTING_SSID=$(bash -c '. "$1" 2>/dev/null || true; printf "%s" "${HOTSPOT_SSID:-}"' _ "$CONF_TARGET")
fi

if [ -z "$SSID" ]; then
  if [ -n "$EXISTING_SSID" ]; then
    SSID="$EXISTING_SSID"
  elif [ "$NON_INTERACTIVE" -eq 0 ] && [ -t 0 ]; then
    read -r -p "Enter your mobile hotspot SSID (exact match): " SSID
  fi
fi

if [ -z "$SSID" ]; then
  echo "[warn] HOTSPOT_SSID is empty. You must set HOTSPOT_SSID in $CONF_TARGET before wowlan-hotspot will arm."
fi

echo "Building wowlan-watch..."
make all

if [ "$USE_STOW" -eq 1 ]; then
  if [ ! -e "$CONF_TARGET" ]; then
    cp "$SCRIPT_DIR/etc/wowlan-hotspot.conf.example" "$CONF_TARGET"
    chmod 644 "$CONF_TARGET"
  fi
  [ -n "$SSID" ] && set_conf_var "$CONF_TARGET" "HOTSPOT_SSID" "$SSID"
  [ -n "$IFACE_ARG" ] && set_conf_var "$CONF_TARGET" "IFACE" "$IFACE_ARG"
  [ -n "$PHY_ARG" ] && set_conf_var "$CONF_TARGET" "PHY" "$PHY_ARG"

  mkdir -p "${DESTDIR:-/}"
  stow -d "$(dirname "$SCRIPT_DIR")" -t "${DESTDIR:-/}" -R "$(basename "$SCRIPT_DIR")"
  echo "Deployed via GNU Stow."
else
  make DESTDIR="$DESTDIR" \
    INSTALL_NM="$OPT_NM" \
    INSTALL_RTW88="$OPT_RTW88" \
    INSTALL_TOUCHPAD="$OPT_TOUCHPAD" \
    install
  [ -n "$SSID" ] && set_conf_var "$CONF_TARGET" "HOTSPOT_SSID" "$SSID"
  [ -n "$IFACE_ARG" ] && set_conf_var "$CONF_TARGET" "IFACE" "$IFACE_ARG"
  [ -n "$PHY_ARG" ] && set_conf_var "$CONF_TARGET" "PHY" "$PHY_ARG"
fi

if [ -z "$DESTDIR" ]; then
  if [ "$OPT_TOUCHPAD" -eq 1 ] && command -v udevadm >/dev/null 2>&1; then
    udevadm control --reload-rules 2>/dev/null || true
    udevadm trigger --subsystem-match=i2c 2>/dev/null || true
  fi
  if [ "$OPT_NM" -eq 1 ] && command -v nmcli >/dev/null 2>&1; then
    nmcli general reload conf 2>/dev/null || true
  fi
fi

echo ""
echo "Installation complete!"
echo "  Config:       $CONF_TARGET"
echo "  rtw88 config: $([ "$OPT_RTW88" -eq 1 ] && echo enabled || echo skipped)"
echo "  ELAN udev:    $([ "$OPT_TOUCHPAD" -eq 1 ] && echo enabled || echo skipped)"
echo "  NM policy:    $([ "$OPT_NM" -eq 1 ] && echo enabled || echo skipped)"
echo ""
echo "Next steps:"
echo "  1. Verify config:  cat $CONF_TARGET"
if [ -n "$DETECTED_PHY" ]; then
  echo "  2. Check triggers: iw phy $DETECTED_PHY wowlan show"
fi
echo "  3. Watch logs:     journalctl -t wowlan-hotspot -f"
if [ "$OPT_RTW88" -eq 1 ]; then
  echo "  4. Note: reboot (or reload rtw88_core) for /etc/modprobe.d/rtw88-wow.conf to persist at boot."
fi
