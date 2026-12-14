#!/usr/bin/env bash
# Recovers the Pi when it loses its internet connection.
# Run as root once a minute by network-watchdog.timer. Docs: docs/network-watchdog.md
#
#   offline 3 min   reload the Wi-Fi driver (once per outage)
#   offline 10 min  reboot, at most once every 6 hours
#
# Try it without changing anything:  DRY_RUN=true STATE_DIR=/tmp/nw SAVE_DIR=/tmp/nw bash network-watchdog.sh

set -uo pipefail

RESET_AFTER="${RESET_AFTER:-180}"                # seconds offline before the Wi-Fi reset
REBOOT_AFTER="${REBOOT_AFTER:-600}"              # seconds offline before a reboot
REBOOT_GAP="${REBOOT_GAP:-21600}"                # minimum seconds between reboots
WIFI="${WIFI:-wlan0}"
# Online = any one of these answers. Names, not IPs, so broken DNS counts as offline.
# HTTPS, not ping, because internet pings get no reply on this network.
URLS="${URLS:-https://github.com https://s3.us-east-2.amazonaws.com https://www.cloudflare.com}"
DRY_RUN="${DRY_RUN:-false}"
STATE_DIR="${STATE_DIR:-/run/network-watchdog}"     # cleared at boot
SAVE_DIR="${SAVE_DIR:-/var/lib/network-watchdog}"   # survives reboots

DOWN_FILE=$STATE_DIR/down-since
RESET_FILE=$STATE_DIR/reset-done
HELD_FILE=$STATE_DIR/reboot-held
REBOOT_FILE=$SAVE_DIR/last-reboot

log() { echo "$*"; }

read_number() {   # prints the number stored in a file, or nothing
  local n=""
  [[ -r $1 ]] && read -r n < "$1"
  if [[ $n =~ ^[0-9]+$ ]]; then echo "$n"; fi
}

online() {
  local url
  for url in $URLS; do
    curl -sI -o /dev/null --connect-timeout 5 --max-time 8 "$url" && return 0
  done
  return 1
}

# Helps tell a Pi problem from a router or internet provider problem
diagnose() {
  local gw router="no default route" direct=failed link
  gw=$(ip -4 route show default | awk '{print $3; exit}')
  if [[ -n $gw ]]; then
    if ping -c 2 -W 2 "$gw" >/dev/null 2>&1; then router="answers ping"; else router="no ping reply"; fi
  fi
  curl -sI -o /dev/null --connect-timeout 5 --max-time 8 https://1.1.1.1 && direct=works
  link=$(cat "/sys/class/net/$WIFI/operstate" 2>/dev/null || echo missing)
  log "Diagnosis: router $router; internet without DNS $direct; $WIFI link $link"
}

reset_wifi() {
  local dev
  dev=$(ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
  if [[ -n $dev && $dev != "$WIFI" ]]; then
    log "Connection uses $dev, not $WIFI: skipping the Wi-Fi reset"
    return
  fi
  log "Resetting Wi-Fi: reloading the brcmfmac driver"
  if [[ $DRY_RUN == true ]]; then log "Dry run: not resetting"; return; fi
  timeout 30 modprobe -r brcmfmac_cyw brcmfmac || log "Driver unload failed"
  sleep 2
  timeout 30 modprobe brcmfmac || log "Driver load failed"
  # NetworkManager reconnects by itself; the next run checks whether it worked
}

reboot_pi() {
  local now last
  now=$(date +%s)
  last=$(read_number "$REBOOT_FILE")
  # The Pi has no clock battery, so an offline clock can run behind. That only delays a reboot.
  if [[ -n $last ]] && (( now - last < REBOOT_GAP )); then
    if [[ ! -e $HELD_FILE ]]; then
      log "Still offline, but the last watchdog reboot was under $((REBOOT_GAP / 3600)) h ago: waiting"
      touch "$HELD_FILE"
    fi
    return
  fi
  if [[ $DRY_RUN == true ]]; then log "Dry run: would reboot now"; return; fi
  # Never reboot without a record of it, or an outage could become a reboot loop
  if ! echo "$now" > "$REBOOT_FILE" || [[ $(read_number "$REBOOT_FILE") != "$now" ]]; then
    log "Can't save the reboot time in $SAVE_DIR: not rebooting"
    return
  fi
  log "Still offline: rebooting"
  sync
  systemctl reboot
}

mkdir -p "$STATE_DIR" "$SAVE_DIR" || exit 1
up=$(cut -d. -f1 /proc/uptime)                   # unaffected by clock changes
since=$(read_number "$DOWN_FILE")

if online; then
  if [[ -n $since ]]; then
    log "Back online after about $((up - since)) s"
    rm -f "$DOWN_FILE" "$RESET_FILE" "$HELD_FILE"
  fi
  exit 0
fi

if [[ -z $since ]]; then
  echo "$up" > "$DOWN_FILE"
  log "Offline: no test site answered"
  diagnose
  exit 0
fi

down=$((up - since))
if (( down >= REBOOT_AFTER )); then
  [[ -e $HELD_FILE ]] || diagnose
  reboot_pi
elif (( down >= RESET_AFTER )) && [[ ! -e $RESET_FILE ]]; then
  log "Offline for $down s"
  diagnose
  touch "$RESET_FILE"                            # first, so a hung reset isn't repeated
  reset_wifi
fi
exit 0
