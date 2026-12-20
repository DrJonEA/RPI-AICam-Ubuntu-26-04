#!/usr/bin/env bash
# aicam-check.sh: health check for the Raspberry Pi AI Camera (Sony IMX500)
# on a Raspberry Pi 5 running Ubuntu 26.04.
# Dr Jon EA, Dec 2026. Read-only: it changes nothing.
# Run as your normal user; it uses sudo only to read the kernel log.

set -u

if [ -t 1 ]; then G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; B=$'\e[1m'; N=$'\e[0m'; else G=; Y=; R=; B=; N=; fi
ok()   { printf '  %s[ OK ]%s %s\n' "$G" "$N" "$*"; }
warn() { printf '  %s[WARN]%s %s\n' "$Y" "$N" "$*"; WARNS=$((WARNS+1)); }
bad()  { printf '  %s[FAIL]%s %s\n' "$R" "$N" "$*"; FAILS=$((FAILS+1)); }
info() { printf '         %s\n' "$*"; }
hdr()  { printf '\n%s%s%s\n' "$B" "$*" "$N"; }
WARNS=0; FAILS=0

CONFIG=/boot/firmware/config.txt
FW_DIR=/lib/firmware
MODELS_DIR=/usr/share/imx500-models

# The sensor's I2C name, e.g. 10-001a or 11-001a: the bus number depends on the
# Pi and the connector, so never assume it.
SENSOR=$(basename "$(ls -d /sys/bus/i2c/drivers/imx500/*-001a 2>/dev/null | head -1)" 2>/dev/null)
[ "$SENSOR" = . ] && SENSOR=""

hdr "1. System"
info "Up:     $(uptime -p)"
info "Kernel: $(uname -r)"
info "Board:  $(tr -d '\0' </proc/device-tree/model)"

hdr "2. Boot config ($CONFIG)"
AUTO=$(grep -E '^camera_auto_detect=' "$CONFIG" | tail -1)
OVL=$(grep -E '^dtoverlay=imx500' "$CONFIG" | tail -1)
if [ -n "$OVL" ]; then
  ok "Overlay loaded by hand: $OVL"
  info "The Pi doesn't depend on detecting the camera at power-on (P3 fix)."
else
  if [ -n "$SENSOR" ]; then
    info "No dtoverlay=imx500 line; ${AUTO:-camera_auto_detect (default)} found the camera this boot."
    info "If it sometimes goes missing at power-on (P3): aicam-setup.sh --port cam0 or cam1."
  else
    warn "No dtoverlay=imx500 line; relying on ${AUTO:-camera_auto_detect (default)}."
    info "Auto-detect sometimes misses the AI Camera at power-on (P3)."
  fi
fi

hdr "3. Kernel: is the camera set up?"
# Pi 5: under axi/pcie/rp1; Pi 4: under soc. Search rather than assume.
DTNODE=$(find -H /proc/device-tree -maxdepth 8 -type d -name 'imx500@1a' 2>/dev/null | head -1)
if [ -n "$DTNODE" ]; then
  ok "Overlay applied: device tree has ${DTNODE#/proc/device-tree}"
else
  bad "No imx500@1a in the device tree: the camera overlay wasn't applied this boot (P3)."
  info "Check the ribbon (power off first) and the dtoverlay line above."
fi

# The camera's RP2040 bridge as an I2C device (it exists even if its driver
# failed), found by its device-tree compatible: other chips can sit at 0x40.
BRIDGE=""
for d in /sys/bus/i2c/devices/*-0040; do
  [ -e "$d/of_node/compatible" ] && grep -qa rp2040 "$d/of_node/compatible" && { BRIDGE=${d##*/}; break; }
done
if [ -n "$BRIDGE" ] && [ -e "/sys/bus/i2c/drivers/rp2040-gpio-bridge/$BRIDGE" ]; then
  ok "Camera's RP2040 bridge (I2C 0x40) has its driver ($BRIDGE)"
else
  [ -n "$DTNODE" ] && bad "RP2040 bridge (I2C 0x40${BRIDGE:+, $BRIDGE}) has no driver: it didn't answer at boot"
fi

KLOG=$(sudo dmesg 2>/dev/null)
FOUND=$(printf '%s\n' "$KLOG" | grep 'Device found is imx500' | tail -1)
DEFER=$(printf '%s\n' "$KLOG" | grep 'deferred probe pending' | grep -E 'aicam|-001a|-0040')
if [ -n "$FOUND" ]; then
  T=$(printf '%s' "$FOUND" | sed -E 's/^\[ *([0-9]+)\..*/\1/')
  ok "Sensor found: $FOUND"
  if [ -n "$DEFER" ] && [ "${T:-0}" -gt 15 ]; then
    warn "Found late (${T} s): the sensor clock got stuck at boot (P2) and was rescued, probably by aicam-rebind."
  else
    info "Found at ${T} s: a normal boot."
  fi
else
  bad "No 'Device found is imx500' in the kernel log: the sensor driver never finished."
  if [ -n "$DEFER" ]; then
    info "It is stuck waiting on the gated clock (P2):"
    printf '%s\n' "$DEFER" | sed 's/^/           /'
    BR=${BRIDGE:-$(printf '%s\n' "$DEFER" | grep -oE '[0-9]+-0040' | head -1)}
    BR=${BR:-10-0040}
    info "Fix now: echo $BR | sudo tee /sys/bus/i2c/drivers/rp2040-gpio-bridge/unbind"
    info "         echo $BR | sudo tee /sys/bus/i2c/drivers/rp2040-gpio-bridge/bind"
  fi
fi

hdr "4. P2 workaround (aicam-rebind.service)"
if systemctl is-enabled aicam-rebind.service >/dev/null 2>&1; then
  STATE=$(systemctl show -p ActiveState,Result aicam-rebind.service | tr '\n' ' ')
  case "$STATE" in
    *ActiveState=activating*) info "Enabled; still in its 20 s wait after boot." ;;
    *Result=success*)         ok "Enabled and ran cleanly ($STATE)" ;;
    *)                        warn "Enabled but didn't finish cleanly ($STATE). See: journalctl -b -u aicam-rebind" ;;
  esac
else
  if [ -n "$FOUND" ] && [ -z "$DEFER" ]; then
    info "Not installed: only needed if the camera is sometimes missing at boot (aicam-setup.sh --rebind)."
  else
    warn "Not installed or not enabled. P2 boots won't be rescued automatically (aicam-setup.sh --rebind)."
  fi
fi

hdr "5. libcamera: can applications see it?"
CAM=$(rpicam-hello --list-cameras 2>/dev/null | grep -E '^[0-9]+ : ')
if [ -n "$CAM" ]; then
  ok "$CAM"
else
  bad "rpicam-hello lists no cameras."
  id -nG | grep -qw video || info "You aren't in the video group: sudo usermod -aG video \$USER, then log in again."
fi

hdr "6. AI pieces (for on-camera models)"
if [ -f "$FW_DIR/imx500_firmware.fpk" ] && [ -f "$FW_DIR/imx500_loader.fpk" ]; then
  ok "Sensor firmware present (imx500-firmware $(dpkg-query -W -f='${Version}' imx500-firmware 2>/dev/null))"
else
  warn "Sensor firmware missing ($FW_DIR/imx500_*.fpk). Ubuntu can't ship it; install Raspberry Pi's imx500-firmware .deb."
fi
NMODELS=$(ls "$MODELS_DIR"/*.rpk 2>/dev/null | wc -l)
if [ "$NMODELS" -gt 0 ]; then
  ok "$NMODELS models in $MODELS_DIR"
else
  warn "No models in $MODELS_DIR. Install Raspberry Pi's imx500-models .deb."
fi
PYERR=$(python3 -c 'from picamera2.devices import IMX500' 2>&1 >/dev/null)
if [ -z "$PYERR" ]; then
  ok "Picamera2's IMX500 helper imports"
else
  warn "Picamera2's IMX500 helper won't import. Python says:"
  printf '%s\n' "$PYERR" | tail -1 | sed 's/^/           /'
fi

hdr "7. Running models as a normal user"
CMA_MB=$(( $(awk '/^CmaTotal/ {print $2}' /proc/meminfo) / 1024 ))
if [ "$CMA_MB" -ge 192 ]; then
  ok "CMA memory pool: ${CMA_MB} MB (camera buffers come from here)"
else
  warn "CMA memory pool only ${CMA_MB} MB: Picamera2 with 12 buffers fails with 'Cannot allocate memory' (P7)."
  info "Fix: dtoverlay=vc4-kms-v3d,cma-256 in $CONFIG, or use --buffers 4."
fi
DBG_MODE=$(stat -c %a /sys/kernel/debug 2>/dev/null)
if [ -z "$SENSOR" ]; then
  info "No sensor this boot, so the IMX500 progress file can't be checked."
elif [ -r "/sys/kernel/debug/imx500-fw:$SENSOR/fw_progress" ]; then
  ok "IMX500 progress file readable without root (/sys/kernel/debug is ${DBG_MODE})"
else
  warn "IMX500 progress file not readable by $(id -un) (/sys/kernel/debug is ${DBG_MODE:-?}): Picamera2 0.3.23 needs sudo (P5)."
  info "Fix: /etc/tmpfiles.d/aicam-debugfs.conf with 'z /sys/kernel/debug 0711 root root -'"
fi

hdr "Summary"
if [ "$FAILS" -eq 0 ] && [ "$WARNS" -eq 0 ]; then
  printf '  %sAll good: the AI Camera is ready.%s\n' "$G" "$N"
elif [ "$FAILS" -eq 0 ]; then
  printf '  %sWorking, with %d warning(s) above.%s\n' "$Y" "$WARNS" "$N"
else
  printf '  %s%d problem(s) and %d warning(s) above.%s\n' "$R" "$FAILS" "$WARNS" "$N"
fi
exit "$FAILS"
