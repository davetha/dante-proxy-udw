# Dante Proxy for UniFi Dream Wall

Keeps a **Dante SOCKS proxy** (running inside a `systemd-nspawn` container) online
on a **UniFi Dream Wall** across reboots **and** firmware updates — with a
one‑line (or double‑click) recovery tool for the rare times it needs a manual
nudge.

## Why this exists

UniFi OS resets the writable layer of `/` on firmware updates, which wipes
`apt`‑installed packages like `systemd-container` (`machinectl` / `systemd-nspawn`).
The container rootfs on `/data` and the config in `/etc` survive, but with the
tooling gone the proxy can't start. The on‑boot hook in this repo re‑provisions
everything automatically on every boot; the recovery tool handles the edge case
where even the hook gets cleared (e.g. a major OS upgrade).

## Quick recovery — the one‑liner

Run this from a Mac or Linux machine that can reach the gateway (office network
or VPN):

```sh
bash -c "$(curl -fsSL https://raw.githubusercontent.com/davetha/dante-proxy-udw/main/recover-dante.command)"
```

Different gateway address? Prefix it:

```sh
DANTE_HOST=192.168.1.1 bash -c "$(curl -fsSL https://raw.githubusercontent.com/davetha/dante-proxy-udw/main/recover-dante.command)"
```

It will: connect over SSH (asking for the gateway password **once** if no SSH key
is set up), re‑install + run the boot hook, and verify `danted` is listening on
`:1088` — printing a green **SUCCESS** or red **FAILED**.

> Running a script straight from the internet executes remote code. It's your own
> repo, but if you'd rather read it first:
> ```sh
> curl -fsSL https://raw.githubusercontent.com/davetha/dante-proxy-udw/main/recover-dante.command -o recover-dante.command
> bash recover-dante.command
> ```

## Mac: double‑click instead (no terminal needed)

For a non‑technical operator who'd rather not touch the command line:

1. Download **`recover-dante.command`** from this repo.
2. Double‑click it. A Terminal window opens.
   - **First time only:** if macOS says it "can't be opened because it is from an
     unidentified developer", right‑click (or Control‑click) the file →
     **Open** → **Open**. After that, double‑click works.
3. If asked, type the Dream Wall's SSH password and press Return. The password
   stays **hidden** as you type — that's normal.
4. Wait for the green **SUCCESS** line, then press Return to close.
   - If you see a red **FAILED** line, screenshot the whole window and send it to
     IT. (Most common cause: not on the office network, or wrong password.)

## What's in here

| Path | Purpose |
|---|---|
| `recover-dante.command` | The recovery tool — curl one‑liner *or* Mac double‑click. Idempotent; safe to run anytime. |
| `dante-onboot/10-dante-proxy.sh` | On‑boot provisioning: installs `systemd-container` (apt first, cached `.deb` fallback), starts the container, verifies `:1088`. |
| `dante-onboot/udm-boot.service` | Standard `unifi-utilities` unit that runs `/data/on_boot.d/*` on boot. |
| `dante-onboot/README.md` | Deep‑dive on the persistence model + manual install steps. |
| `unifi-common-udw-patch/` | Upstream fix adding the Dream Wall to the on‑boot‑script installer's model gate (submitted as [unifi-common#696](https://github.com/unifi-utilities/unifi-common/pull/696)). |

## How auto‑recovery works (short version)

1. `udm-boot.service` (in `/etc`, survives firmware updates) runs everything in
   `/data/on_boot.d/` on boot.
2. `10-dante-proxy.sh` (on the persistent `/data` SSD) reinstalls
   `systemd-container`, symlinks the container rootfs, ensures the `.nspawn`
   config, starts the container, and verifies `danted` on `:1088` — failing loudly
   if it can't.

Full details and manual install instructions are in
[`dante-onboot/README.md`](dante-onboot/README.md).

## Configuration

| Env var | Default | Meaning |
|---|---|---|
| `DANTE_HOST` | `192.168.0.1` | Gateway address |
| `DANTE_USER` | `root` | SSH login |

SSH host‑key checking is intentionally skipped by the recovery tool — the Dream
Wall regenerates its host key after firmware updates, which would otherwise block
a non‑technical user. It still prefers your SSH key and only falls back to a
password prompt.

## Security note

The proxy is an **open SOCKS5 listener** on `:1088` (no auth, any‑to‑any) — this is
intentional for a trusted LAN segment. Add authentication or source restrictions
in `danted.conf` if `:1088` is ever reachable from untrusted networks.
