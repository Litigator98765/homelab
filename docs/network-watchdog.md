# Network watchdog

**Added:** 2026-12-14 · **Runs:** every minute on the host, as root (systemd timer)

Gets the Pi back online when its connection stalls. If it stays offline, the Pi resets its Wi-Fi, then reboots.

## Why

Two S3 backup runs died on 2026-12-13/14 when the Pi lost its network after hours of steady uploading.
Wi-Fi still showed as connected, and the Pi stayed offline until it was rebooted. Turning off Wi-Fi power
saving didn't prevent the second drop. The cause isn't confirmed: it could be the Pi's Wi-Fi or the router.
Ethernet is the better fix; this is the safety net.

## What it does

| Offline for | Action |
|---|---|
| first failed check | log it, with a diagnosis |
| 3 minutes | reload the Wi-Fi driver, once per outage (skipped if the default route isn't Wi-Fi) |
| 10 minutes | reboot, at most once every 6 hours |

- **Online** means at least one of three HTTPS sites answers. It doesn't use ping, because internet pings get
  no reply on this network.
- The 6-hour limit stops an internet or router outage from rebooting the Pi in a loop.
- Containers come back by themselves after a reboot, except ones stopped by hand with `unless-stopped`.
- **A reboot ends a running S3 backup.** Start it again from the Actions tab; uploaded files are skipped.

## Install or update

```bash
sudo bash network-watchdog/install.sh      # from the repo root
```

This copies the script to `/usr/local/sbin/network-watchdog` and the units to `/etc/systemd/system/`.
Run it again after editing anything in `network-watchdog/`.

## Using it

```bash
systemctl list-timers network-watchdog.timer                # is it running?
journalctl -t network-watchdog --since "7 days ago"         # drops, resets and reboots
sudo systemctl stop network-watchdog.timer                  # pause until the next boot
sudo systemctl disable --now network-watchdog.timer         # turn off
```

It logs nothing while the connection is fine.

## Reading the diagnosis

| Log says | Likely problem |
|---|---|
| router `no ping reply` | the Pi's Wi-Fi, or the router itself |
| router `answers ping`, internet without DNS `failed` | router or internet provider |
| internet without DNS `works` | DNS (router or Tailscale) |

If the Wi-Fi reset brings it back (`Back online` soon after `Resetting Wi-Fi`), suspect the Pi's Wi-Fi.
Also check whether other devices are offline at the same time.

## Testing

```bash
# Simulate being offline, changing nothing. Run twice: the first run only records the outage.
DRY_RUN=true STATE_DIR=/tmp/nw SAVE_DIR=/tmp/nw URLS=https://nope.invalid RESET_AFTER=0 \
  bash network-watchdog/network-watchdog.sh
```

Tested 2026-12-14 with simulated outages and the reset and reboot commands stubbed out. **Not tested yet:** a
real driver reload, or recovery from a real drop.
