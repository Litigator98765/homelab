# Rebuild Runbook — Pi Homelab

How to set this homelab up again from scratch: a new Pi, a new SD card, and/or a new SSD.
Run the steps in order. Every config value here was checked against the running Pi on
2026-12-13.

**Target:** Raspberry Pi 4 (4 GB) · Raspberry Pi OS 64-bit (Debian 13 "trixie", aarch64) · user `litigator` · hostname `raspberrypi`
**Layout:** OS on the microSD card; everything else on a USB SSD at `/mnt/ssd`
**Repo:** `github.com/<github-user>/homelab` (**public**) — config + docs only, no secrets or data
**Backup workflow:** private repo `homelabBackupRunner` (see [`backup.md`](backup.md))

> **Only the SD card died?** The SSD still has everything. Do steps 1–6 (in step 5 **skip the
> format**, just mount it), then `docker compose up -d` in each folder under `/mnt/ssd/compose`
> and redo step 11 (Samba) and step 13 (runner). See [Replacing only the SD card](#replacing-only-the-sd-card).

---

## 0. Before you start: what is *not* in git

These are needed for a full restore and must come from a backup, not the repo:

| What | Where it lives | If lost |
|---|---|---|
| Immich photos | `/mnt/ssd/compose/immich/library/` | Restore from S3 `immich/` (Deep Archive, ~48 h thaw) |
| Immich database | `/mnt/ssd/compose/immich/postgres/` | Restore a dump from S3 `immich-db/` into the **same Immich version** |
| Samba share (incl. iPhone backup) | `/mnt/ssd/nas/` | Restore from S3 `nas/` (Glacier Flexible Retrieval, ~5–12 h thaw) |
| Immich DB password | `/mnt/ssd/compose/immich/.env` | Password manager copy; or generate a new one (only matters if restoring the old DB files) |
| Beszel key + token | `/mnt/ssd/compose/beszel/.env` | Get new ones from the hub (step 10) |
| Jellyfin settings + libraries | `/mnt/ssd/compose/jellyfin/config/` | Re-create the admin user and libraries |
| Jellyfin media | `/mnt/ssd/media/` | **Not backed up**: re-copy from source |
| Portainer settings | `/mnt/ssd/compose/portainer/data/` | Just re-create the admin user |
| AWS key + ntfy topic | GitHub secrets in private `homelabBackupRunner` | Create a new access key for IAM user `pi-backup` |
| Tailscale login | `/var/lib/tailscale/` (SD card) | Just log in again |
| System config | `/etc/...` (SD card) | Recreated by the steps below |

> ⚠️ The S3 backup is **still being set up** (no run yet). See
> [`backup.md` → Setup status](backup.md#setup-status). Restore steps: [`backup.md` → Restoring](backup.md#restoring).

---

## 1. Flash the OS and check the hardware

Flash **Raspberry Pi OS (64-bit)** with Raspberry Pi Imager. In the Imager settings set
hostname `raspberrypi`, user `litigator`, Wi-Fi, and enable SSH.

After first boot:

```bash
cat /proc/device-tree/model     # expect: Raspberry Pi 4 Model B
uname -m                        # expect: aarch64
free -h
df -h /
sudo apt update && sudo apt full-upgrade -y
```

The current Pi boots to the desktop (`graphical.target`) with console autologin on tty1.
Optional: `sudo raspi-config` → System → Boot → Console to free RAM.

## 2. Enable container memory stats

Pi OS disables the memory cgroup by default, so `docker stats` shows `0B / 0B`.

```bash
sudo cp /boot/firmware/cmdline.txt /boot/firmware/cmdline.txt.bak
sudo sed -i '$ s/$/ cgroup_enable=memory cgroup_memory=1/' /boot/firmware/cmdline.txt
cat /boot/firmware/cmdline.txt  # must still be ONE line, ending in cgroup_memory=1
sudo reboot
```

If the Pi won't boot: put the card in another computer and copy `cmdline.txt.bak`
over `cmdline.txt` on the boot partition.

## 3. Install Docker

```bash
curl -fsSL https://get.docker.com | sh       # also installs containerd
sudo usermod -aG docker $USER
newgrp docker                   # or log out and back in
docker --version                # current: 29.10.0
docker compose version          # current: v5.8.0
```

Don't pull any images yet: Docker's data moves to the SSD in step 6.

## 4. Install Tailscale (on the host, not in Docker)

```bash
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up --qr          # scan the QR on your phone — browser login hit ERR_SSL_PROTOCOL_ERROR last time
tailscale status                # check the owner is the right account
```

If wrong account: `sudo tailscale logout` and run `sudo tailscale up --qr` again.

Then in the Tailscale admin console:
- Remove the **old** `raspberrypi` machine if it's still listed (otherwise the new one becomes `raspberrypi-1`)
- **Disable key expiry** on the new Pi

## 5. Mount the SSD at `/mnt/ssd`

**New, empty SSD only** — format it (this erases it; check the device name first):

```bash
lsblk                                         # find the SSD, usually sda
sudo parted /dev/sda --script mklabel gpt mkpart primary ext4 0% 100%
sudo mkfs.ext4 -L ssd /dev/sda1
```

**Every time** (new or existing SSD):

```bash
sudo mkdir -p /mnt/ssd
sudo chattr +i /mnt/ssd                       # immutable while EMPTY → nothing lands on the SD card if the SSD is missing
sudo blkid /dev/sda1                          # copy the UUID
sudo cp /etc/fstab /etc/fstab.bak
echo 'UUID=<ssd-uuid> /mnt/ssd ext4 defaults,noatime,nofail,x-systemd.device-timeout=10s 0 2' | sudo tee -a /etc/fstab
sudo systemctl daemon-reload
sudo mount -a && findmnt /mnt/ssd             # must show /dev/sda1
sudo chown litigator:litigator /mnt/ssd       # new SSD only
```

`noatime` = don't write "last read" times · `nofail` = boot continues without the SSD ·
`x-systemd.device-timeout=10s` = only wait 10 s for it · `2` = fsck it after the root FS.

## 6. Move Docker + containerd data to the SSD

Docker 29 stores images in **containerd**, so both have to move.

```bash
sudo systemctl stop docker docker.socket containerd

echo '{ "data-root": "/mnt/ssd/docker" }' | sudo tee /etc/docker/daemon.json
sudo cp /etc/containerd/config.toml /etc/containerd/config.toml.bak
sudo sed -i '1i root = "/mnt/ssd/containerd"' /etc/containerd/config.toml   # must be line 1

# Docker, containerd and Samba must not start until the SSD is mounted
for s in docker containerd smbd; do
  sudo mkdir -p /etc/systemd/system/$s.service.d
  printf '[Unit]\nRequiresMountsFor=/mnt/ssd\n' | sudo tee /etc/systemd/system/$s.service.d/ssd.conf
done
sudo systemctl daemon-reload
sudo systemctl start containerd docker

docker info | grep 'Docker Root Dir'          # /mnt/ssd/docker
head -1 /etc/containerd/config.toml           # root = "/mnt/ssd/containerd"
```

containerd logs a harmless "migrated from version 0" config warning. Swap is zram (in RAM), so
nothing else needs to move.

## 7. Clone the config repo

```bash
sudo apt install -y git
git config --global user.name "<your name>"
git config --global user.email "<your github email>"
git clone https://github.com/<github-user>/homelab.git /mnt/ssd/compose   # public repo: no token needed
cd /mnt/ssd/compose
mkdir -p portainer/data immich/library immich/postgres jellyfin/config jellyfin/cache \
         beszel/beszel_data beszel/beszel_agent_data beszel/beszel_socket
mkdir -p /mnt/ssd/media/movies /mnt/ssd/media/Shows /mnt/ssd/nas /mnt/ssd/.beszel
```

**Existing SSD:** the folders are already there; just `cd /mnt/ssd/compose && git pull`.

## 8. Portainer

```bash
cd /mnt/ssd/compose/portainer
docker compose pull
docker compose up -d
docker logs portainer 2>&1 | grep setup_token   # one-time token for first login
```

Open `https://raspberrypi:9443` (accept the self-signed cert), paste the setup token,
create the admin user. Skip Edge Compute (single host).

> Portainer only gives you a few minutes to create the admin user after first start.
> If it times out: `docker restart portainer` and try again.

## 9. Immich

Create `.env` from the template with a fresh database password:

```bash
cd /mnt/ssd/compose/immich
cp .env.example .env
sed -i "s/^DB_PASSWORD=.*/DB_PASSWORD=$(openssl rand -hex 16)/" .env
grep -E 'TZ|UPLOAD_LOCATION|DB_DATA_LOCATION|IMMICH_VERSION' .env
# TZ=America/New_York · UPLOAD_LOCATION=./library · DB_DATA_LOCATION=./postgres · IMMICH_VERSION=v3
```

**If restoring data:** either copy the old `library/` and `postgres/` folders in *before* starting
and use the **old** `DB_PASSWORD`, or start empty and restore a dump (from S3 `immich-db/` or
`library/backups/`) following Immich's backup-and-restore docs. Set `IMMICH_VERSION` to the exact
version in the dump's file name (e.g. `v3.4.2`) first.

```bash
docker compose pull
docker compose up -d
docker compose ps               # wait until all 4 show (healthy), ~1–2 min
```

Open `http://raspberrypi:2283` and run onboarding with the same settings as before:
- Map: **on** · Version check: **on**
- Storage template: **on**, `{{y}}/{{y}}-{{MM}}/{{filename}}`
- Admin → Settings → Machine Learning: **off** to save RAM (re-enable if wanted, then Jobs → Missing)
- Admin → Settings → Job settings: concurrency **1** for Thumbnails, Smart Search, Face Detection, Video Conversion

Phone app: server URL `http://raspberrypi:2283`. In Settings → Networking, turn on
automatic URL switching (`http://raspberrypi.local:2283` at home, Tailscale URL away).

## 10. Jellyfin and Beszel

**Jellyfin** (host network so the Roku can find it):

```bash
cd /mnt/ssd/compose/jellyfin
echo 'MEDIA_DIR=/mnt/ssd/media' > .env        # .env.example still says /home/litigator/media — don't copy it
docker compose up -d
```

Open `http://raspberrypi.local:8096`, create the admin user, add libraries using the
**container** paths `/media/movies` (Movies) and `/media/Shows` (Shows). Paths are case-sensitive.
Turn **off** trickplay + chapter images; hardware acceleration **None**.

**Beszel** (there is no `.env.example`; the agent needs a key + token from the hub):

```bash
cd /mnt/ssd/compose/beszel
docker compose up -d beszel                   # hub only first
```

Open `http://raspberrypi.local:8090`, create the admin account → **Add System**: name `raspberrypi`,
Host/IP `/beszel_socket/beszel.sock`. Copy the Public Key and Token into `.env`:

```bash
cat > .env <<'EOF'
KEY="<public key from the hub>"
TOKEN="<token from the hub>"
EOF
docker compose up -d                          # starts the agent too
```

## 11. Samba file share (on the host)

```bash
sudo apt install samba -y
sudo smbpasswd -a litigator                   # Samba has its own password list
```

Add at the bottom of `/etc/samba/smb.conf`:

```ini
[nas]
   comment = Samba share
   path = /mnt/ssd/nas
   read only = no
   valid users = litigator
```

```bash
testparm -s                                   # check config
sudo systemctl restart smbd
systemctl is-enabled smbd                     # enabled
```

The `RequiresMountsFor` drop-in for `smbd` was created in step 6. From Windows:
`\\raspberrypi.local\nas`, user `litigator` + the Samba password.
**Never share** `/mnt/ssd/docker`, `/mnt/ssd/containerd` or `/mnt/ssd/compose`.

## 12. Claude Code (optional)

```bash
curl -fsSL https://claude.ai/install.sh | bash
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bashrc && source ~/.bashrc
claude --version
```

To reach the Pi from the Claude phone app, log in and trust a working folder first:

```bash
mkdir -p ~/claude && cd ~/claude
claude                                  # log in, accept the trust prompt, then /exit
claude remote-control --name "Pi"       # test: "Connected", then Ctrl+C
```

Then run it as a service:

```bash
mkdir -p ~/.config/systemd/user
cat > ~/.config/systemd/user/claude-remote.service <<'EOF'
[Unit]
Description=Claude Remote Control
StartLimitIntervalSec=0

[Service]
WorkingDirectory=%h/claude
Environment=PATH=%h/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=%h/.local/bin/claude remote-control --name "Pi" --capacity 2
Restart=always
RestartSec=15

[Install]
WantedBy=default.target
EOF
sudo loginctl enable-linger $USER
systemctl --user daemon-reload
systemctl --user enable --now claude-remote
systemctl --user status claude-remote
```

## 12b. Require a password for sudo

Do this last if you want passwordless `sudo` during the rebuild. Make sure you know the password first
(root is locked), and keep a second window open with `sudo -i` until the test works.

```bash
sudo mv /etc/sudoers.d/010_pi-nopasswd /root/010_pi-nopasswd.bak
sudo -k && sudo whoami                  # should ask for the password, then print root
```

## 13. Off-site backup runner

Only after the rest works. Full checklist: [`backup.md` → Setup status](backup.md#setup-status).

```bash
sudo -v ; curl https://rclone.org/install.sh | sudo bash   # rclone
groups litigator                                           # must include docker
mkdir ~/actions-runner && cd ~/actions-runner
# download + extract the **linux-arm64** runner (not x64), using the commands from the PRIVATE
# homelabBackupRunner repo → Settings → Actions → Runners → New self-hosted runner
./config.sh --url https://github.com/<github-user>/homelabBackupRunner --token <token> --labels pi-backup
sudo ./svc.sh install litigator && sudo ./svc.sh start
```

> Never register the runner to the public `homelab` repo; a fork pull request could run code on the Pi.

The old runner registration shows as offline in GitHub: remove it under Settings → Actions → Runners.
Check that the new one shows the `pi-backup` label; the workflow won't run without it.

## 14. Verify everything

```bash
sudo reboot
# after it comes back:
findmnt /mnt/ssd                                 # /dev/sda1
docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Label "com.docker.compose.project.working_dir"}}'
# 8 containers Up, all from /mnt/ssd/compose/<app>:
# portainer, jellyfin, beszel, beszel-agent, immich_server, immich_machine_learning, immich_postgres, immich_redis
docker stats --no-stream                         # memory column shows real numbers, not 0B
systemctl is-enabled docker containerd smbd tailscaled ssh   # all enabled
systemctl --user is-active claude-remote          # active (if step 12 was done)
tailscale status                                 # raspberrypi online
```

From the phone on **cellular** (Wi-Fi off): open the Immich app and confirm it connects.

---

## Replacing only the SD card

The SSD holds all data and the repo, so only the SD-card config has to be redone:

1. Steps 1–4 (OS, cmdline, Docker, Tailscale).
2. Step 5 **without** formatting: create `/mnt/ssd`, `chattr +i`, add the fstab line with the existing UUID, mount.
3. Step 6 (Docker + containerd paths, drop-ins). Existing images and containers are picked up.
4. `cd /mnt/ssd/compose/<app> && docker compose up -d` for portainer, immich, jellyfin, beszel.
5. Step 11 (Samba), steps 12 and 12b (optional), step 13 (runner: re-register, the old one stays offline).
6. Step 14.

---

## Quick reference

| Service | URL | Compose file |
|---|---|---|
| Immich | `http://raspberrypi:2283` (Tailscale) · `http://raspberrypi.local:2283` (home) | `immich/docker-compose.yml` |
| Jellyfin | `http://raspberrypi.local:8096` (home only) | `jellyfin/docker-compose.yml` |
| Beszel | `http://raspberrypi.local:8090` | `beszel/docker-compose.yml` |
| Portainer | `https://raspberrypi:9443` | `portainer/docker-compose.yml` |
| Samba | `\\raspberrypi.local\nas` | `/etc/samba/smb.conf` |
| SSH | `ssh litigator@raspberrypi` | — |

Update a stack: `cd /mnt/ssd/compose/<service> && docker compose pull && docker compose up -d && docker image prune -f`
