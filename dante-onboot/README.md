# Dante proxy persistence on the UniFi Dream Wall

Keeps the `danted` SOCKS proxy (in the `debian-custom` systemd-nspawn container)
running across reboots **and** UniFi OS firmware updates.

## The problem this solves

The Dream Wall's `/` is an overlay (`lowerdir=/mnt/.rofs` read-only firmware
squashfs + writable upper on `/dev/boot6`). A **firmware update resets the
writable layer**, so anything `apt`-installed — notably `systemd-container`
(`machinectl` / `systemd-nspawn`) — disappears. `/data` (the container rootfs)
and `/etc` (the `.nspawn` config) are preserved.

Result: after each firmware update the proxy stops coming up until someone
manually reinstalls `systemd-container` and runs `machinectl start`. This setup
automates that.

> Observed example: firmware `5.1.15UDW...260528` landed 2026-05-28 and took the
> proxy down until this hook was installed.

## How it works

1. `/etc/systemd/system/udm-boot.service` (standard unifi-utilities unit) runs
   every file in `/data/on_boot.d/` on boot. It lives in `/etc`, which survives
   firmware updates.
2. `/data/on_boot.d/10-dante-proxy.sh` re-provisions the proxy each boot:
   - installs `systemd-container` — **apt first** (adapts to current OS libs),
     cached `.deb` in `/data/custom/boot/cache/` as offline fallback;
   - symlinks the rootfs into `/var/lib/machines/`;
   - ensures `/etc/systemd/nspawn/debian-custom.nspawn`;
   - `machinectl start debian-custom`;
   - verifies `danted` is listening on `:1088` (fails loudly otherwise).
3. Logs to `/data/custom/boot/dante-boot.log` and syslog (tag `dante-boot`).

> Note: the official `remote_install.sh` does **not** list the Dream Wall in its
> supported-model gate, so it refuses to run on this device. The `udm-boot`
> mechanism itself is model-agnostic, so the unit is installed manually here.
> File names match the official layout, so the upstream tool stays compatible.

## Install (manual, one time)

```sh
install -D -m 0755 10-dante-proxy.sh /data/on_boot.d/10-dante-proxy.sh
install -D -m 0644 udm-boot.service  /etc/systemd/system/udm-boot.service
systemctl daemon-reload
systemctl enable udm-boot
systemctl start  udm-boot      # runs the on-boot script now
```

## Verify / operate

```sh
ss -tlnp | grep :1088                 # proxy listening?
machinectl status debian-custom       # container state
tail -n 50 /data/custom/boot/dante-boot.log
systemctl status udm-boot             # boot hook present + enabled?
```

## Recovery after a MAJOR UniFi OS upgrade

`udm-boot.service` lives in `/etc` and normally survives. If a major OS jump
clears it (proxy down, `systemctl status udm-boot` missing), re-run the
**Install** steps above — the script and cached `.deb` under `/data` are intact.

## Security note

`danted.conf` exposes an **open SOCKS5 proxy**: `0.0.0.0:1088`, no auth
(`socksmethod: none`), allow any-to-any, on `br0`. Fine on a trusted segment;
add authentication / source restrictions if `:1088` is reachable from untrusted
networks.
