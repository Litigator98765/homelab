#!/usr/bin/env bash
# Install or update the network watchdog:  sudo bash network-watchdog/install.sh
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run with sudo" >&2; exit 1; }
cd "$(dirname "${BASH_SOURCE[0]}")"
bash -n network-watchdog.sh
# Root-owned copies, so editing the repo can't change what runs as root
install -o root -g root -m 755 network-watchdog.sh /usr/local/sbin/network-watchdog
install -o root -g root -m 644 network-watchdog.service network-watchdog.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable network-watchdog.timer
systemctl restart network-watchdog.timer
systemctl start network-watchdog.service         # one check now; does nothing when online
systemctl list-timers network-watchdog.timer --no-pager
echo "Installed. Log: journalctl -t network-watchdog"
