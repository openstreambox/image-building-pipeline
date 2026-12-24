# CeraLive First-Boot Guide

Getting from a freshly-flashed card to a live stream. Every step here is
verifiable against the runtime scripts under `mkosi/runtime/`; integration-branch
changes are not a claim that a new image has completed boot qualification.

---

## Table of Contents

1. [Flash the image](#1-flash-the-image)
2. [Power on and wait](#2-power-on-and-wait)
3. [WiFi provisioning portal](#3-wifi-provisioning-portal)
4. [Finding the device on your network](#4-finding-the-device-on-your-network)
5. [First SSH login](#5-first-ssh-login)
6. [Accessing CeraUI](#6-accessing-ceraui)
7. [First stream](#7-first-stream)

---

## 1. Flash the image

Build the image first (see [`docs/DEVICE-BRINGUP.md`](DEVICE-BRINGUP.md) §2),
then write it to a microSD card or eMMC. Both release downloads and local builds
produce `.raw.xz` transport artifacts. Local builds also retain the uncompressed,
sparse `.raw` under `images/<board>/` for direct `dd` or OTA work.

For a **published** channel release, download the flash image from this checkout
with `curl`, `openssl`, `python3`, `sha256sum`, and `xz` installed:

```bash
tools/flash-download.sh --board rock-5b-plus --channel beta \
  --out images --jobs 8 --keyring /path/to/ota-manifest-root.pem --decompress
# Verified output: images/rock-5b-plus/<version>/flash.raw
```

Without `--channel` the tool asks for `stable`. A channel that has no image for
the board yet ends in `HTTP 404`; pick another one.

The tool verifies the detached CMS signature against the supplied **manifest**
root, checks the publisher's two-file `index.json` and `SHA256SUMS`, downloads
only the flash parts (not the RAUC bundle) in bounded parallel, and checks each
part and the assembled `flash.raw.xz` against SHA-256. `--decompress` additionally
checks the decompressed `flash.raw` against the manifest's `raw_sha256`; omit it
to keep only the compressed artifact. Re-running the same command reuses verified
parts; incomplete parts resume with HTTP Range and mismatches are re-fetched up
to three times. An absent `--keyring` emits a warning: SHA-256 alone detects
accidental corruption but **does not authenticate who published the metadata**.
Use the dedicated OTA manifest root, not a device TLS key or a private signing
key. **Validation [PARTIAL]:** signed drill-channel flash downloads, interruption
and resume passed for Rock 5B+ and Orange Pi 5+ in the 2026-10-19 drills. Those
used bench trust, not production-release qualification. A full override-free
candidate boot with the newly pinned packages remains pending; no stable OS
image publication is implied by the CeraUI package release.

If you already know and trust the exact published release URL and SHA-256 from a
verified channel manifest, `aria2c -x8 -s8` can instead range-download the
logical file through the images Worker. It does **not** perform CMS or checksum
verification for you:

```bash
aria2c -c -x8 -s8 -d images \
  'https://images.ceralive.tv/releases/<board>/<version>/flash.raw.xz'
# Compare the resulting file's sha256sum with the signed manifest's flash.sha256;
# after xz -dk, compare the raw file with flash.raw_sha256 before flashing.
```

**microSD (dd):**

```bash
BOARD_DIR="images/rock-5b-plus"
IMAGE="${BOARD_DIR}/$(ls -t "${BOARD_DIR}"/*.raw | head -1 | xargs basename)"

sudo dd if="${IMAGE}" of=/dev/sdX bs=4M status=progress conv=fsync
sudo sync
```

For either a local build or a downloaded release candidate, verify the compressed
transport before decompressing, then flash the resulting raw bytes:

```bash
sha256sum -c <timestamp>.raw.xz.sha256
xz -dk <timestamp>.raw.xz
sudo dd if=<timestamp>.raw of=/dev/sdX bs=4M status=progress conv=fsync
sudo sync
```

The candidate also includes `raw.sha256`, which identifies the decompressed bytes.
The production bench tool verifies both digests automatically and compares the
whole-media readback with that decompressed raw digest.

Replace `/dev/sdX` with your card's device node. Double-check with `lsblk`
before running — dd to the wrong device is destructive.

**eMMC (rkdeveloptool):** see [`docs/DEVICE-BRINGUP.md`](DEVICE-BRINGUP.md) §4
for the maskrom-mode procedure.

Insert the card and apply power. Do not hold the maskrom button during a normal
boot.

---

## 2. Power on and wait

The board boots U-Boot from the `boot` partition, selects slot A, and starts
the Debian kernel. Several one-shot first-boot services run before the device
is reachable:

| Service | What it does | Source |
|---------|-------------|--------|
| `ceralive-hostname.service` | Claims the device's selected `.local` name with Avahi | `mkosi/customize/postinst.d/hostname.sh` |
| `ceralive-ssh-firstboot.service` | Regenerates per-device SSH host keys, disables root password login, puts the default user's password entry from the backend's settings onto the booted slot (locked until the backend sets one when the settings hold none), marks the password expired once per card (cleared by the backend's first password) | `mkosi/runtime/ceralive-ssh-firstboot.sh` |
| `ceralive-tls-firstboot.service` | Keeps a per-device self-signed TLS cert aligned with the committed hostname | `mkosi/runtime/ceralive-tls-firstboot.sh` |
| `ceralive-provision.service` | Evaluates whether to start the WiFi provisioning portal | `mkosi/runtime/ceralive-provision.sh` |
| `ceralive.service` | Starts the CeraUI backend on port 18080 | CeraUI `.deb` + `mkosi/runtime/button-ingress/50-button-ingress.conf` |
| `ceralive-button-ingress.service` | Browser front door on ports 80 and 443; proxies to `127.0.0.1:18080`. `nginx.service` is masked | `mkosi/runtime/button-ingress/` |

**Timing:** the provisioning service waits up to 75 seconds for any network
connectivity before deciding whether to start the WiFi portal
(`ceralive-provision.sh`: `GRACE_SECONDS="${CERALIVE_PROVISION_GRACE:-75}"`). On a device with no
stored WiFi profile and no wired uplink, expect roughly 75-90 seconds before
the setup hotspot appears. If a modem, cable or second Wi-Fi adapter gets online
after that and nobody uses the hotspot, the hotspot goes away about a minute later
and the normal page is there. Once somebody has joined the hotspot, it stays until ten
minutes after they have left.

---

## 3. WiFi provisioning portal

This section applies to a device with **no stored WiFi credentials and no
wired/modem uplink**. If the device already has a wired connection or a stored
WiFi profile (e.g. after an OTA update), the portal does not start — skip to
[§4](#4-finding-the-device-on-your-network).

### 3.1 Connect to the setup hotspot

The device broadcasts a WPA2 hotspot:

| Parameter | Value |
|-----------|-------|
| SSID | `CeraLive-Setup-<short-id>` (last 4 hex digits of the machine-id) |
| Passphrase | `ceralive-setup` |
| Gateway / portal address | `192.168.42.1` |

Source: `ceralive-provision.sh` (`AP_PASSPHRASE`, `ap_ssid()`).

Connect your phone or laptop to this network. Most operating systems detect the
captive portal automatically and open a sign-in page. If yours does not, open a
browser and navigate to `http://192.168.42.1/`.

### 3.2 Submit your WiFi credentials

The portal page shows a network picker pre-populated with SSIDs the device
scanned before switching to AP mode (a single radio cannot scan while in AP
mode, so the list was cached beforehand). You can also type a network name
manually.

Fill in the network name and password, then tap **Connect**.

- SSID: 1-32 characters (required)
- Password: leave empty for an open network, or 8-63 characters for WPA2

Source: `ceralive-portal.sh` `handle_post()` (validation and profile write via
`nmcli`).

### 3.3 What happens next

After you submit, the portal page says "Connecting…". The device then:

1. Answers your browser with the connecting page.
2. Drops the setup hotspot (the `CeraLive-Setup-*` network disappears from
   your WiFi list).
3. Switches `wlan0` to client mode and joins your network.
4. Restarts CeraUI and the button ingress so the page is reachable on the new IP.

Source: `ceralive-provision.sh` `connect_target()` and `teardown_ap()`.

**If the hotspot reappears**, the password was wrong or the join timed out. The
device deletes the bad profile, shows an error banner on the portal page, and
re-arms the hotspot so you can retry. Reconnect to `CeraLive-Setup-*` and try
again.

Source: `ceralive-provision.sh` lines 379-385 (failure path).

### 3.4 OTA updates preserve your credentials

WiFi credentials are stored in NetworkManager's `/data`-backed profile store.
A RAUC A/B update preserves `/data`, so the portal does not start after an
update — the device rejoins your network automatically.

Source: `ceralive-provision.sh` `stored_wifi_profile_count` (EC4 comment).
A network the portal saved but never managed to join does not count: if the
device lost power before the join was verified and the network does not come
up within the grace window on the next boot, the profile is deleted and the
setup hotspot comes back with an error banner.

---

## 4. Finding the device on your network

Fresh installs use a per-device hostname such as `ceralive-012345abcdef.local`.
Look for the selected hostname on the device console or in your router's
device list. The image derives the suffix from the persistent machine ID and
sets the hostname before NetworkManager starts DHCP and Avahi publishes mDNS.
Updates preserve existing names such as `ceralive.local` and `ceralive2.local`.

The boot seed commits a provisional local identity to the runtime hostname,
`/etc/hostname`, `/etc/hosts`, and `/data`. If there is no publishable LAN
address yet, CeraUI starts normally and the reconciliation timer checks
publication once the interface has an address.

Once a publishable address exists, the service accepts a final claim only after
Avahi confirms ownership. If another live device already owns the name, the
reconciler appends an index to the base, starting at 2. The per-device base and
selected index are kept under `/data/ceralive/`. The local allocation lock stays
under `/run`.

A claim attempt waits for at most 120 seconds, with each Avahi command bounded to
3 seconds; systemd caps the full attempt at 150 seconds. Once a shared collision
domain exists, unavailable or malformed Avahi responses fail closed rather than
guessing ownership. The local allocation lock is bounded to 10 seconds. The
private setup-hotspot address is deliberately excluded because separate devices
cannot arbitrate ownership across isolated APs; Ethernet IPv4 link-local is still
accepted as a real shared collision domain. After a local name change, the
reconciler refreshes TLS/the button ingress and hawkBit enrollment and requeues boot
assessment. CeraUI and its stream keep running. An HTTPS client may need to
reconnect using the new name. If only Avahi's publication drifted, reclaiming
the same name leaves consumers running. A pending refresh from an interrupted
attempt is still retried.

The periodic check detects a conflict within 30 seconds after Avahi exposes it.
Any resulting re-claim uses the same 120-second global budget and 3-second call
timeouts. Malformed or unavailable snapshots cause no identity mutation and are
retried by the next timer activation.

```bash
# Resolve the selected mDNS name (from any machine on the same LAN)
avahi-resolve-host-name <selected-hostname>.local

# Or ping it
ping <selected-hostname>.local

# Compare the selected runtime, static, and published names on the device.
hostname
cat /etc/hostname
cat /data/ceralive/hostname_base  # per-device installs
cat /data/ceralive/host_index
busctl --system call org.freedesktop.Avahi / \
  org.freedesktop.Avahi.Server GetHostName
```

If mDNS is not working on your network (some enterprise or cellular networks
block multicast), find the device's IP from your router's DHCP lease table, or
check the device's HDMI/serial console output.

The boot healthcheck logs a warning with IP-fallback guidance if mDNS
self-resolution fails — it does not mark the boot unhealthy or trigger a RAUC
rollback.

Source: `ceralive-healthcheck.sh` `check_mdns_resolution()`.

---

## 5. First SSH login

### 5.1 Default user

The provisioned user is `ceralive`. It is a member of `sudo` and the streaming
hardware groups.

**There is no default password.** The account ships password-locked (`passwd
-l`). Root is also password-locked.

Source: `mkosi/customize/users.sh` (password-lock); `docs/ssh-hardening.md`.

### 5.2 Connecting

```bash
ssh ceralive@<selected-hostname>.local
```

On a production image `ssh.service` is not enabled, and the account ships
password-locked, so password SSH login is not the first-access path. Use the
web page first (see §6), then:

- **CeraUI SSH Access**: after you create the UI password, open Settings →
  Developer → SSH Access, turn SSH on, and copy the password the page shows.
  The backend mints that password at first start (`ensureSshPasswordProvisioned`).
- **Key-based SSH**: add your public key through the SSH Access dialog, or on
  the console to `/home/ceralive/.ssh/authorized_keys`. That path is a symlink
  to `/data/ceralive/ssh/authorized_keys`, so operator keys survive A/B updates.
- **Root key-based SSH**: root retains key-based access for recovery
  (`PermitRootLogin prohibit-password`).
- **Console**: a debug image can unlock `ceralive` with the build-time hash.
  A production image keeps the account locked until the backend sets a password.

Source: `docs/ssh-hardening.md`; `mkosi/customize/postinst.d/tls-ssh.sh`
(`production image: ssh.service NOT enabled`).

### 5.3 The password-expired mark

On the very first boot, while the account is still locked,
`ceralive-ssh-firstboot.service` runs `chage -d 0 ceralive`, at most once per
card (flag-guarded at `/data/ceralive/ssh/ssh-firstboot.done`). This marks the
account's password as expired. Setting a password clears the
mark. The backend sets the account's password at its first start (a random one
made on the device, shown to the signed-in owner in the web interface's SSH
dialog), and the guard is ordered before the backend, so the mark is always set
first and cleared by that step. The first login with the shown password asks
for no new password.

Source: `ceralive-ssh-firstboot.sh`, the block headed "(3) Force default-user password change at first login".

### 5.4 SSH host key fingerprint

The image bakes shared host keys at build time. On first boot,
`ceralive-ssh-firstboot.service` regenerates unique per-device keys with
`ssh-keygen -A` and persists them under `/data/ceralive/ssh/host-keys/`. The
fingerprint is stable across reboots and A/B OTA slot swaps.

If your SSH client warns about a changed host key after an OTA update, that is
unexpected — the persisted keys should be restored onto the new slot. Check
`journalctl -u ceralive-ssh-firstboot` for details.

Source: `ceralive-ssh-firstboot.sh` `ensure_host_keys()`.

---

## 6. Accessing CeraUI

CeraUI is the on-device control plane. It is reachable on two ports:

| Port | URL | Notes |
|------|-----|-------|
| 80 | `http://<selected-hostname>.local/` | Button ingress front door |
| 443 | `https://<selected-hostname>.local/` | Same front door, TLS with the per-device certificate; proxies to CeraUI on `127.0.0.1:18080` |

Both ports are real, supported entry points. There is no redirect from 80 to
443. `nginx.service` is masked on current images.

Source: `docs/button-ingress.md`; `mkosi/runtime/button-ingress/ingress.py`
(`FrontDoor([(80, None), (443, context)])`, backend `127.0.0.1:18080`);
`mkosi/customize/postinst.d/services.sh` `setup_button_ingress`.

### 6.1 The self-signed certificate warning

The first time you open `https://<selected-hostname>.local/` (for example
`https://ceralive.local/` or `https://ceralive2.local/`), your browser
shows a "self-signed / not secure" warning. This is expected.

The device mints a per-device self-signed certificate on first boot. It cannot
use a CA-signed certificate because it is a headless appliance on a private LAN
with no public DNS name and no inbound path for an ACME challenge.

To proceed: click through the browser's "Advanced" or "Proceed anyway" option.
The cert is stable across reboots and OTA updates while the selected hostname is
unchanged. If a later network merge forces the device from (for example)
`ceralive.local` to `ceralive2.local`, the device replaces the certificate with
one for the committed name and the browser may ask you to accept it once more.

The certificate's CN and SAN are set to `<hostname>.local` plus the device's
IPv4 at the time of generation.

Source: `ceralive-tls-firstboot.sh` (`certificate_matches_identity` and the
temporary key/cert commit); `docs/button-ingress.md`.

### 6.2 WebSocket connections through the TLS proxy

CeraUI uses a same-origin WebSocket for telemetry and RPC. The button ingress
forwards WebSocket upgrades, so `wss://` connections through port 443 work
without any frontend change.

Source: `mkosi/runtime/button-ingress/ingress.py` (Upgrade/websocket handling).

### 6.3 Verify the services are running

```bash
ssh ceralive@<selected-hostname>.local

# CeraUI backend
systemctl status ceralive.service

# browser front door (nginx is masked)
systemctl status ceralive-button-ingress.service

# TLS cert (generated on first boot)
ls -la /data/ceralive/tls/

# Boot healthcheck result
journalctl -u ceralive-healthcheck.service -n 30
```

---

### 6.4 Updates after first boot [PARTIAL]

The image pins stable CeraUI v2026.12.0, whose update orchestrator handles both
APT packages and RAUC OS updates when the image advertises the required
capabilities. Use CeraUI for discovery and installation; there is no separate
first-boot OS downloader or required manual `ceralive-update` invocation.
OS updates come from `images.ceralive.tv` through signed channel manifests and
stage the inactive slot. Activation waits for a clean idle shutdown or reboot;
an unclean power loss does not activate a staged slot. Package commit blocks
stream start; starting a stream aborts an in-flight update download.

After boot, the healthcheck alone confirms the running slot. The lagged mirror
may then restore the other slot; do not manually mark the running slot good.
The legacy hawkBit updater stays disabled and masked. See
[Update Paths](../README.md#update-paths--unified-orchestrator-image-qualification-partial)
for the drill evidence and limits: multi-uplink failover, a full override-free
candidate boot and amd64 hardware remain unverified.

---

## 7. First stream

Once CeraUI is reachable, open it in your browser and follow the in-app setup
to configure your stream destination, bitrate, and bonded links.

For the full CeraUI reference, see the CeraUI documentation in the `CeraUI/`
repository.

---

## Troubleshooting

### Setup hotspot does not appear

The portal only starts when there are no stored WiFi profiles on `/data` AND no
connectivity appears within 75 seconds. Check:

- Is a wired cable plugged in? The device may have found connectivity via
  Ethernet and skipped the portal.
- Did a previous provisioning attempt leave a stored profile? Check on the
  device console: `nmcli connection show`. A profile saved through the portal
  whose join was never verified (`/data/ceralive/provision/pending-join`
  exists) does not count; the hotspot returns once the grace window expires.
- To force the portal regardless: create the file
  `/data/ceralive/provision/force-portal` and reboot.

Source: `ceralive-provision.sh` `should_start_portal()`.

### Device does not appear on the network after provisioning

After the hotspot disappears, wait 10-15 seconds for the device to join your
network and start CeraUI. Try the selected `.local` hostname shown on the device
or look up its address in your router's device list.

If it still does not appear, check the journal on the device console:

```bash
journalctl -t ceralive-provision -t ceralive-portal -n 50
```

### CeraUI is unreachable on port 80

During WiFi provisioning `ceralive-button-ingress.service` is stopped so the portal
can use port 80. It starts again when provisioning completes, or when the device is online
another way and nobody has used the hotspot for a while. A phone that stays connected to
`CeraLive-Setup-*` keeps the normal page away: disconnect it, or run
`ceralive-provision teardown` on the device console. If provisioning failed
partway through, restart them manually:

```bash
systemctl start ceralive.service
systemctl start ceralive-button-ingress.service
```

### HTTPS not working

Check that the TLS cert was generated:

```bash
ls /data/ceralive/tls/
# Should show ceralive.crt and ceralive.key

journalctl -u ceralive-tls-firstboot.service
journalctl -u ceralive-button-ingress.service
```

If the cert is missing, run the firstboot service manually:

```bash
systemctl start ceralive-tls-firstboot.service
systemctl restart ceralive-button-ingress.service
```

Do not start `nginx.service` on a current image: it is masked, and the button
ingress owns ports 80 and 443.

### Hostname retries and boot health

Hostname allocation allows six starts per two-minute window, with ten seconds
between automatic retries. This tolerates short Avahi/D-Bus startup faults while
bounding persistent failures, without a ten-minute identity outage. After a
start limit, the reconciliation timer should request another attempt once the
window expires; timer recovery still needs device verification. Operators can
retry immediately after fixing the cause with:

```sh
systemctl reset-failed ceralive-hostname.service
systemctl start ceralive-hostname.service
```

Identity refresh restarts TLS-firstboot. The button ingress requires that unit
(`PartOf=ceralive-tls-firstboot.service`), so a certificate change restarts the
front door. nginx stays masked.

Reconciliation restarts an activating boot healthcheck after a name change,
giving it a fresh assessment deadline. Completed checks are only started, so
completed boot confirmation is not restarted. Slot-sync wants and follows
mark-good and checks that it is active before starting; a later stop/restart
does not interrupt an admitted mirror. Its script also refuses a missing or
stale current-boot/build/package health receipt before copying anything.
