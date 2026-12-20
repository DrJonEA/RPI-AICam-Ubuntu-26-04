#!/usr/bin/env bash
# aicam-setup.sh: set up the Raspberry Pi AI Camera (Sony IMX500) on a
# Raspberry Pi 5 running Ubuntu 26.04, ready to run models on the camera.
#
# Dr Jon EA, Dec 2026 (drjonea.co.uk). Written from a real bench setup; read
# it before you run it. No warranty: it changes /boot/firmware/config.txt
# (with a backup) and installs packages from Ubuntu and from Raspberry Pi.
# It's a helper, not a run-and-forget installer: run --dry-run first and read
# it, then run with -y (or without, to be asked at each change), then check
# the result with aicam-check.sh.
#
# Usage:  sudo ./aicam-setup.sh [options]
#   --port auto|cam0|cam1  auto (default) keeps camera_auto_detect. cam0 or cam1
#                          loads the camera overlay by hand, which is more
#                          reliable if auto-detect sometimes misses the camera.
#   --cma MB               CMA memory for camera buffers (default 256; Ubuntu gives 64)
#   --no-debugfs           don't let normal users read the IMX500 progress file
#                          (then Picamera2's IMX500 code needs sudo)
#   --rebind               install a boot-time service that re-binds the camera's
#                          RP2040 bridge if the sensor didn't come up (a workaround
#                          for a camera that is sometimes missing at boot; normally not needed)
#   --user NAME            user to add to the video group (default: the sudo user)
#   --dry-run              show what would be done, change nothing
#   -y, --yes              don't ask before each change

set -euo pipefail

FW_VER="0.FF23+3"
MODELS_VER="1.0.0-1"
POOL="https://archive.raspberrypi.org/debian/pool/main/i"
FW_URL="$POOL/imx500-firmware/imx500-firmware_${FW_VER//+/%2B}_all.deb"
MODELS_URL="$POOL/imx500-models/imx500-models_${MODELS_VER}_all.deb"
CONFIG=/boot/firmware/config.txt
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

PORT=auto; CMA=256; DEBUGFS=1; REBIND=0; DRY=0; YES=0
TARGET_USER="${SUDO_USER:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --port) PORT="$2"; shift 2 ;;
    --cma) CMA="$2"; shift 2 ;;
    --no-debugfs) DEBUGFS=0; shift ;;
    --rebind) REBIND=1; shift ;;
    --user) TARGET_USER="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    -y|--yes) YES=1; shift ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (try --help)"; exit 2 ;;
  esac
done
case "$PORT" in auto|cam0|cam1) ;; *) echo "--port must be auto, cam0 or cam1"; exit 2 ;; esac

if [ -t 1 ]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; N=$'\e[0m'; else B=; G=; Y=; R=; N=; fi
step() { printf '\n%s== %s%s\n' "$B" "$*" "$N"; }
say()  { printf '   %s\n' "$*"; }
ok()   { printf '   %s[ OK ]%s %s\n' "$G" "$N" "$*"; }
warn() { printf '   %s[WARN]%s %s\n' "$Y" "$N" "$*"; }
die()  { printf '   %s[FAIL]%s %s\n' "$R" "$N" "$*"; exit 1; }
run()  { if [ "$DRY" = 1 ]; then printf '   (dry run) %s\n' "$*"; else "$@"; fi; }
did()  { if [ "$DRY" = 1 ]; then printf '   [ -- ] Would be done: %s\n' "$*"; else ok "$*"; fi; }
ask()  {
  [ "$YES" = 1 ] || [ "$DRY" = 1 ] && return 0
  read -r -p "   $* [Y/n] " a; case "$a" in n|N|no|No) return 1 ;; *) return 0 ;; esac
}
CHANGED_BOOT=0
# No apt pop-ups (Ubuntu's "restart services?" screen) in the middle of the run.
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a

step "0. Checks"
[ "$(id -u)" = 0 ] || die "Run with sudo: sudo $0 $*"
. /etc/os-release
if [ "${ID:-}" = ubuntu ] && [ "${VERSION_ID:-}" = "26.04" ]; then
  ok "Ubuntu $VERSION_ID"
else
  warn "This was written for Ubuntu 26.04; this is ${PRETTY_NAME:-unknown}."
  ask "Carry on anyway?" || exit 1
fi
MODEL=$(tr -d '\0' </proc/device-tree/model 2>/dev/null || echo unknown)
case "$MODEL" in *"Raspberry Pi 5"*) ok "$MODEL" ;; *) warn "Written for a Raspberry Pi 5; this is: $MODEL"; ask "Carry on anyway?" || exit 1 ;; esac
[ -f "$CONFIG" ] || die "$CONFIG not found"
[ -n "$TARGET_USER" ] || warn "No user to add to the video group (run with sudo from your own account, or use --user)."

step "1. Camera software from Ubuntu's archive"
say "libcamera, rpicam-apps, Picamera2, and OpenCV (Picamera2's IMX500 code needs it,"
say "but Ubuntu's python3-picamera2 package doesn't pull it in)."
run apt-get update
run apt-get install -y libcamera-tools rpicam-apps python3-picamera2 python3-opencv curl
did "Camera software installed"

step "2. IMX500 firmware and models from Raspberry Pi"
say "Ubuntu can't ship the sensor's firmware (licensing), so this fetches Raspberry Pi's"
say ".deb files: firmware $FW_VER and models $MODELS_VER (about 70 MB). Neither touches"
say "Ubuntu's camera software."
if dpkg -s imx500-firmware >/dev/null 2>&1 && dpkg -s imx500-models >/dev/null 2>&1; then
  ok "Already installed: imx500-firmware $(dpkg-query -W -f='${Version}' imx500-firmware), imx500-models $(dpkg-query -W -f='${Version}' imx500-models)"
elif ask "Download and install them?"; then
  if [ "$DRY" = 1 ]; then TMP=/tmp/aicam-debs; else TMP=$(mktemp -d); chmod 755 "$TMP"; trap 'rm -rf "$TMP"' EXIT; fi
  FW_DEB="$TMP/imx500-firmware_${FW_VER}_all.deb"
  MODELS_DEB="$TMP/imx500-models_${MODELS_VER}_all.deb"
  run curl -fSL -o "$FW_DEB" "$FW_URL"
  run curl -fSL -o "$MODELS_DEB" "$MODELS_URL"
  if [ "$DRY" = 0 ]; then
    [ "$(dpkg-deb -f "$FW_DEB" Package)" = imx500-firmware ] || die "Unexpected firmware package"
    [ "$(dpkg-deb -f "$MODELS_DEB" Package)" = imx500-models ] || die "Unexpected models package"
  fi
  run apt-get install -y "$FW_DEB" "$MODELS_DEB"
  did "Firmware and models installed"
else
  warn "Skipped: no on-camera models without these."
fi

step "3. Camera access for ${TARGET_USER:-(no user)}"
if [ -n "$TARGET_USER" ]; then
  if id -nG "$TARGET_USER" | grep -qw video; then ok "$TARGET_USER is already in the video group"
  else run usermod -aG video "$TARGET_USER"; did "Added $TARGET_USER to the video group (log in again for it to apply)"; fi
fi

step "4. Boot settings ($CONFIG)"
BACKUP="$CONFIG.aicam-$(date +%Y%m%d-%H%M%S)"
backup_once() { if [ ! -f "$BACKUP" ] && [ "${BACKED_UP:-0}" = 0 ]; then run cp "$CONFIG" "$BACKUP"; say "Backup: $BACKUP"; BACKED_UP=1; fi; }

say "CMA memory: Picamera2 takes its camera buffers from it; Ubuntu gives the Pi 5 only 64 MB."
# Only lines that apply to every Pi: before any [section] or under [all].
# Lines under [pi4], [cm4] and so on don't apply to a Pi 5, so leave them alone.
vc4_lines() {  # $1 = plain|cma|other
  awk -v want="$1" '
    /^\[/ { sec=$0; next }
    /^dtoverlay=vc4-kms-v3d$/      { k = (sec=="" || sec=="[all]") ? "plain" : "other" }
    /^dtoverlay=vc4-kms-v3d,.*cma/ { k = (sec=="" || sec=="[all]") ? "cma" : "" }
    k==want { printf "%s ", NR } { k="" }' "$CONFIG"
}
PLAIN=$(vc4_lines plain); HASCMA=$(vc4_lines cma); OTHER=$(vc4_lines other)
if [ -n "$PLAIN" ]; then
  if ask "Set CMA to ${CMA} MB (dtoverlay=vc4-kms-v3d,cma-${CMA}) on line(s) ${PLAIN% }?"; then
    backup_once
    if [ "$DRY" = 1 ]; then say "(dry run) add ,cma-${CMA} to line(s) ${PLAIN% }"
    else
      NEW=$(awk -v lines=" $PLAIN" -v cma="$CMA" 'index(lines, " " NR " ") { $0 = $0 ",cma-" cma } 1' "$CONFIG")
      printf '%s\n' "$NEW" > "$CONFIG"
    fi
    CHANGED_BOOT=1; did "CMA set to ${CMA} MB on line(s) ${PLAIN% }"
  fi
elif [ -n "$HASCMA" ]; then
  ok "A CMA size is already set (line ${HASCMA% }); left alone"
else
  warn "No 'dtoverlay=vc4-kms-v3d' line under [all]; add ',cma-${CMA}' to it by hand if you need more CMA."
fi
[ -z "$OTHER" ] || say "Left line(s) ${OTHER% } alone: they're under a section for other boards (e.g. [pi4])."

if [ "$PORT" != auto ]; then
  say "Camera overlay by hand on $PORT, instead of auto-detect."
  if grep -qE '^dtoverlay=imx500' "$CONFIG"; then
    ok "An imx500 overlay line is already there: $(grep -E '^dtoverlay=imx500' "$CONFIG" | head -1)"
  elif grep -qE '^camera_auto_detect=1$' "$CONFIG"; then
    if ask "Replace camera_auto_detect=1 with dtoverlay=imx500-pi5,$PORT?"; then
      backup_once
      run sed -i "s/^camera_auto_detect=1\$/camera_auto_detect=0\ndtoverlay=imx500-pi5,$PORT/" "$CONFIG"
      CHANGED_BOOT=1; did "Camera overlay set to imx500-pi5,$PORT"
    fi
  else
    warn "No 'camera_auto_detect=1' line found; add 'dtoverlay=imx500-pi5,$PORT' by hand."
  fi
else
  say "Leaving camera_auto_detect as it is (use --port cam0 or cam1 to set the overlay by hand)."
fi

step "5. Picamera2 without sudo"
if [ "$DEBUGFS" = 1 ]; then
  say "Ubuntu's Picamera2 opens the sensor's upload-progress file in /sys/kernel/debug,"
  say "which only root can enter. This lets other users pass through that folder (0711)"
  say "to files they can name, without listing it. Fine on a single-user robot Pi; think"
  say "twice on a shared machine (or use --no-debugfs and run models with sudo)."
  if ask "Open /sys/kernel/debug to 0711 at every boot?"; then
    if [ "$DRY" = 1 ]; then say "(dry run) write /etc/tmpfiles.d/aicam-debugfs.conf"
    else echo 'z /sys/kernel/debug 0711 root root -' > /etc/tmpfiles.d/aicam-debugfs.conf; fi
    run systemd-tmpfiles --create /etc/tmpfiles.d/aicam-debugfs.conf
    did "Done (now and at each boot)"
  fi
else
  say "Skipped (--no-debugfs): run Picamera2 IMX500 scripts with sudo."
fi

if [ "$REBIND" = 1 ]; then
  step "6. Boot-time rescue for the camera's RP2040 bridge"
  say "If the camera's RP2040 doesn't answer when the kernel first asks (seen with one of"
  say "our two cameras), the sensor never comes up. From 20 s after boot this re-binds the"
  say "bridge, for up to about 4 minutes, only when the sensor is missing."
  if [ "$DRY" = 1 ]; then say "(dry run) write /usr/local/sbin/aicam-rebind.sh and aicam-rebind.service"
  else
    cat > /usr/local/sbin/aicam-rebind.sh <<'EOF'
#!/bin/sh
# Re-bind the AI Camera's RP2040 bridge if the IMX500 sensor didn't come up at boot.
# The I2C bus number depends on the Pi and the connector, so look for every
# AI Camera bridge rather than assume one (other chips can sit at 0x40 too).
# The bridge can stay busy for minutes after boot (seen 20 Dec), so keep trying for about four
# minutes, and exit 1 if the camera never comes up so systemd shows it failed.
sleep 20
DRV=/sys/bus/i2c/drivers/rp2040-gpio-bridge
found=0; failed=0
for d in /sys/bus/i2c/devices/*-0040; do
  [ -e "$d/of_node/compatible" ] && grep -qa rp2040 "$d/of_node/compatible" || continue
  found=1; dev=${d##*/}; bus=${dev%-0040}
  [ -e "/sys/bus/i2c/drivers/imx500/$bus-001a" ] && continue
  up=0; try=1
  while [ "$try" -le 14 ]; do
    [ -e "$DRV/$dev" ] && echo "$dev" > "$DRV/unbind" 2>/dev/null
    sleep 1
    if echo "$dev" > "$DRV/bind" 2>/dev/null; then
      for i in 1 2 3 4 5 6 7 8 9 10; do
        [ -e "/sys/bus/i2c/drivers/imx500/$bus-001a" ] && { up=1; break; }
        sleep 1
      done
    fi
    [ "$up" = 1 ] && { echo "re-bound the RP2040 bridge $dev on try $try: camera up"; break; }
    echo "try $try: $dev still not answering"
    try=$((try + 1)); sleep 5
  done
  [ "$up" = 1 ] || { echo "gave up on $dev: power off and reseat the camera cable"; failed=1; }
done
[ "$found" = 1 ] || echo "camera not detected at boot: nothing to re-bind"
exit "$failed"
EOF
    chmod +x /usr/local/sbin/aicam-rebind.sh
    cat > /etc/systemd/system/aicam-rebind.service <<'EOF'
[Unit]
Description=Re-bind AI Camera RP2040 bridge if the IMX500 did not probe
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/aicam-rebind.sh
TimeoutStartSec=420

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable aicam-rebind.service
  fi
  did "aicam-rebind.service installed"
else
  step "6. Boot-time rescue for the camera's RP2040 bridge: skipped"
  say "Not needed normally; only if your camera is sometimes missing at boot (add --rebind)."
fi

step "7. Tools"
for t in aicam-check.sh aicam-detect.py aicam-web.py; do
  if [ -f "$HERE/$t" ]; then run install -m 755 "$HERE/$t" "/usr/local/bin/$t"; did "$t -> /usr/local/bin"
  else say "$t not next to this script; skipped"; fi
done

step "Done"
if [ "$CHANGED_BOOT" = 1 ]; then
  say "Boot settings changed: reboot, then run:  aicam-check.sh"
  say "Then try:  aicam-detect.py   or   aicam-web.py  (and open http://<this Pi>:8000)"
  [ "$DRY" = 1 ] || ! ask "Reboot now?" || run reboot
else
  say "Log out and back in (for the video group), then run:  aicam-check.sh"
  say "Then try:  aicam-detect.py   or   aicam-web.py  (and open http://<this Pi>:8000)"
fi
