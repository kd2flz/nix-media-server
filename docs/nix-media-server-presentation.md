---
marp: true
theme: default
paginate: true
size: 16:9
header: 'nix-media-server — Fundamentals'
footer: 'nix-media-server — open source, unlicensed'
---

<style>
section {
  font-size: 26px;
  background: #0f141b;
  color: #d7e0ea;
}
h1, h2, h3 { color: #7fd1ff; }
strong { color: #ffd479; }
code { background: #1b2634; color: #9be89b; }
section.lead { text-align: center; }
section.lead h1 { font-size: 54px; }
section.lead p { color: #9fb1c2; }
blockquote { border-left: 4px solid #7fd1ff; color: #a9bccd; }

/* Tables: the default theme is light, so force dark-theme contrast */
table {
  font-size: 22px;
  border-collapse: collapse;
  color: #d7e0ea;
}
table thead th {
  background: #172433;
  color: #7fd1ff;
  border: 1px solid #2f4459;
  padding: 6px 12px;
}
table tbody td {
  background: #101b26;
  color: #d7e0ea;
  border: 1px solid #2f4459;
  padding: 6px 12px;
}
table tbody tr:nth-child(even) td { background: #16222f; }
</style>

<!-- _class: lead -->

# nix-media-server

### Fundamentals: what it is, how it works, and **why**

An 8-minute tour of a declarative, multi-site, GitOps-managed media platform

<!--
[0:00] Eight minutes, bottom-up: disks and OS, the automation that drives them,
then the media services on top.
-->

---

## The problem we were solving

- Media servers are **pets**: hand-built, hand-patched, undocumented
- Every site drifted; no repeatable rebuild
- Secrets lived in shell history and config files

**Goal:** one repo that rebuilds *any* host identically — and deploys itself.

<!--
[0:25] The origin story: machines maintained one at a time. The bet that follows
is on two ideas — declarative config and GitOps.
-->

---

## What it actually is

A **NixOS flake** that builds multi-site media servers:

| Layer | Choice |
|-------|--------|
| OS | NixOS — declarative, atomic generations, rollback |
| Apply | **Comin** — pull-based GitOps agent |
| Secrets | **sops-nix** (age, per-host SSH keys where registered) |
| Storage | **BTRFS RAID1** + Samba where configured |
| Media | Jellyfin / Emby, Audiobookshelf, Wizarr, Dispatcharr |
| Observability | Prometheus + Grafana + dead-man switch |
| Fleet | Nanitor + Quest KACE |

> Pushing to the right branch **is** the deploy. There is no central deploy pipeline.

<!--
[0:50] The map. `flake.lock` pins nixpkgs and every input, so a rebuild is
reproducible; each rebuild is a new generation you can roll back at boot.
-->

---

## Repo & module map

`flake.nix` discovers hosts and injects the shared stack into each one:

```text
flake.nix          # discovers hosts; wires modules + sops + comin
modules/
  common.nix       # SSH, admin user, Podman, GC, auto-reboot, NetworkManager/Avahi, GNOME
  media-server.nix # services.mediaServer.* — the big option tree
  monitoring.nix   # Prometheus, Grafana, exporters, alert rules
hosts/<host>/
  default.nix      # site-specific toggles only (tiny)
  hardware.nix     # disks, filesystems, bootloader
secrets/secrets.yaml
```

Convention: options live under `services.<name>.<option>.enable`; modules are the
shared 90%, host files are the 10% that differs.

<!--
[0:50] The repo map. common.nix also holds SSH hardening, the admin user, and
the daily Nix GC (which also prunes a stale default `system` profile that Comin never advances). Point worth landing: a host file ends up being a page of
toggles, not a system.
-->

---

## Host auto-discovery

`flake.nix` scans `hosts/` at evaluation time:

- A directory is a host **iff** it has both `default.nix` and `hardware.nix`
- Directory name **must equal** `networking.hostName`
- Adding a host = adding a directory. **No flake edit.**

```nix
hostNames = builtins.filter (host:
  builtins.pathExists ./hosts/${host}/default.nix &&
  builtins.pathExists ./hosts/${host}/hardware.nix)
  (builtins.attrNames (builtins.readDir ./hosts));
```

<!--
[1:20] Convention over registration. The trap: Comin matches hostname to the
config key at runtime, so a directory-name mismatch silently pulls the wrong config.
-->

---

## Storage & file access

- Where configured, `/srv/media` is two-disk **BTRFS RAID1** — data *and* metadata mirrored
- Mount options `compress=zstd nofail autodefrag`; **`nofail`** means it still boots without a drive
- Monthly `btrfs.autoScrub` (on RAID hosts) + `smartd` for integrity and drive health
- Failover is online: `btrfs replace start /dev/disk/by-id/<old> /dev/disk/by-id/<new> /srv/media`

**Samba** — how files get onto the array:
- One writable `media` share, **SMB3 minimum**, `smb encrypt = required`
- Users need a Linux account **and** an `smbpasswd` entry
- Explorer's "Map Network Drive" works fine — just tick **"Connect using different credentials"**

<!--
[1:50] Storage is the part you can't rebuild from git, so it gets the most defensive
posture: mirroring, checksums, scheduled scrubs, SMART, and nofail.
-->

---

## Caddy: reverse proxy & TLS

Caddy is the **main vhost ingress** on `:80/:443`; monitoring endpoints bind to `127.0.0.1`, but several media services (Emby/Wizarr/Dispatcharr host networking and Audiobookshelf on `13378`) also listen directly.

- Vhosts are rendered **conditionally** per enabled service: `jellyfin.<domainBase>`, `books.<domainBase>`, `invites.<domainBase>`, `grafana.<domainBase>`, …
- Adding a web-facing service means adding one vhost block — there is no abstraction above it.

TLS modes:
- `none` — plain HTTP
- `internal` — Caddy's own CA (great for LAN-only)
- **PKCS#12 wildcard** — a real cert, extracted from sops at activation:

```nix
tls.pkcs12File         = config.sops.secrets.media_tls_pk12_<suffix>.path;
tls.pkcs12PasswordFile = config.sops.secrets.media_tls_pk12_pass.path;
```

<!--
[2:20] The wildcard cert is base64'd into sops; an activation script extracts PEM
cert+key before systemd starts. Caddy is the main vhost entry point, while Emby/Wizarr/Dispatcharr/Audiobookshelf
are also exposed directly; monitoring endpoints stay loopback-only, so Grafana/Prometheus never bind to 0.0.0.0.
-->

---

## GitOps: Comin

Each host runs **comin**, which polls GitHub and applies *its own* config.

```nix
getCominBranch = host: if host == "<sandbox-host>" then "dev" else "main";
```

| Push to | Deploys to |
|---------|------------|
| `dev` | **sandbox host only** |
| `main` | all production hosts |
| `testing-<host>` | that host, `test` (no bootloader change) |

Comin can activate a generation but **cannot reboot** — so `common.nix` adds
`nixos-auto-reboot`: it compares booted vs. built kernel/initrd and reboots only in
the **03:00–05:00** window (wall message, 1-minute grace, cancellable).

**PR gate:** PRs targeting `main` or `dev` run `nix flake check`, the unit/shell tests, and
`scripts/change-impact.sh`, which diffs each host's evaluated config and flags
kernel/initrd/NVIDIA changes (reboot) and unit restarts. A reboot-class change
fails the check until the PR is labelled `approved-for-downtime`.

**Tests ship with changes:** `./tests/run-all.sh` runs flake check, Node tests and
per-feature harnesses. Expectations are derived from each host's config, never
hardcoded hostnames, so a new host is covered automatically.

<!--
[2:50] Comin is the heart of "why": the sandbox is the canary, then changes promote
to main via a PR. Auto-reboot is the piece Comin can't do — without it, kernel patches
land in the store but never take effect until someone reboots.
-->

---

## Secrets: sops-nix

- Encrypted `secrets/secrets.yaml` — **safe to commit**
- Each host with a registered age recipient decrypts at boot with its **SSH host key**; `P32338` still needs its recipient added
- **Per-host by convention**: `emby_api_key_<suffix>`, `media_tls_pk12_<suffix>`, `kace_host_<host>`
- Add a host → add its age key to `.sops.yaml` → `sops updatekeys`
- Rendered to `/run/*` env files at start — **never** interpolated into the Nix store

<!--
[3:20] Trust is anchored to machine identity. The store is world-readable, so the
hard rule is: secret values never enter a derivation. Per-host suffixes matter —
a future host may be a different site/organization, so we don't share keys by default.
-->

---

## Monitoring & the dead-man switch

- Exporters: node, smartctl, blackbox, Comin, plus per-service probes; Caddy has a scrape target but HTTP metrics are not currently enabled
- **Prometheus** `127.0.0.1:9001` · **Grafana** `127.0.0.1:3000` (loopback only, Caddy-proxied)
- Alerts declared in `monitoring.nix`: CPU/memory, disk >90%, Jellyfin/Emby/Audiobookshelf/Comin/Dispatcharr/live-EPG down, NVIDIA health
- **Dead-man switch** — covers "the whole host is gone":

```nix
services.monitoring.enableDeadManSwitch = true;
services.monitoring.deadManURLFile = config.sops.secrets.deadman_url_<host>.path;
```

A timer pings the heartbeat URL every 30 seconds at `:30`; if the pings stop, the *absence* alerts you.

<!--
[3:50] Internal alerts are push-blind: Grafana can't report its own host being down.
The external heartbeat turns silence into a notification. Monitoring endpoints bind to loopback.
-->

---

## Fleet management: Nanitor + KACE

Two opt-in external agents for enterprise visibility:

**Nanitor** — security / health posture
- Shared `nanitor_enroll_token` + `nanitor_endpoint` secrets
- Needs a per-host override for a v7 enrollment-key formatting bug upstream

**Quest KACE AMP** — SMA inventory & patching (`konea` / `KSchedulerConsole`)
- **Deliberately per-host** `kace_host_<host>` secret — the SMA host can differ per site
- Host is read at *runtime*, so it never enters the Nix store

<!--
[4:15] These report into external management tooling. KACE has no shared default
on purpose: each host declares its own so a future site can differ.
-->

---

## Media components & GPU

| Component | Role | Delivery |
|-----------|------|----------|
| **Jellyfin** / **Emby** | Media server (pick one) | native / Podman · :8096 |
| **Audiobookshelf** | Audiobooks & podcasts | native · :13378 |
| **Wizarr** | Invites / onboarding | :5690 |
| **Dispatcharr** | IPTV stream manager | Podman · :9191 |
| **live-sports-epg** | Sports XMLTV generator | Node systemd · :8098 |

`jellyfin.enable` and `emby.enable` are **mutually exclusive** (enforced by an assertion).

Hardware transcoding is one knob: `services.mediaServer.gpu = "intel" | "nvidia" | "none"`
— it fans out to drivers, `video`/`render` groups, and Podman GPU passthrough.

<!--
[4:45] Same module tree, toggled per host. GPU is one option but wires drivers, group
membership, device access, and container passthrough; Pascal cards need the legacy
driver and matched CUDA capabilities.
-->

---

## Dispatcharr, EPG & reconciliation

- **Dispatcharr** manages IPTV sources, channels, EPG, and VOD — containerized
- **EPG auto-match** timer keeps new channels mapped (disabled by default; 15 min when enabled)
- **live-sports-epg** reads *Dispatcharr's own* M3U, matches games against ESPN's free API
  (team aliases + fuzzy matching), and emits XMLTV with logos and "Upcoming:" placeholders

> Lesson learned: never let two clients poll one IPTV provider concurrently —
> throttled/truncated responses can wipe channel groups.

<!--
[5:15] The newest, most custom part. The M3U source must be Dispatcharr's export, not
the provider directly — concurrent polls corrupted the channel list once, so we removed
the second poller.
-->

---

## Composing it all: one host

```nix
networking.hostName = "<host>";              # must match directory
sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
services.monitoring.enable = true;
services.monitoring.enableDeadManSwitch = true;
services.monitoring.deadManURLFile = config.sops.secrets.deadman_url_<host>.path;

services.mediaServer = {
  enable = true;
  domainBase = "media.<example.com>";
  gpu = "nvidia";
  jellyfin.enable = true;  # or emby.enable = true
  samba.enable = true; nanitor.enable = true; kace.enable = true;
};
services.btrfs.autoScrub.enable = true;
```

Everything else — modules, sops, comin, agents — is injected by the flake.

<!--
[5:45] A production host file is this small. That's the payoff of the module map:
per-site config is a page of toggles, not a system.
-->

---

<!-- _class: lead -->

# Why it works

**Declarative** → rebuildable, rollbackable
**GitOps** → push-to-deploy, sandbox-first
**Layered modules** → per-site config stays tiny
**Secrets anchored to host identity** → safe to commit, hard to leak
**Outside-in monitoring** → silence is a signal

*Push to `dev`, watch it land on the canary, promote to `main`.*

<!--
[Closing] The through-line: bet on declarative config and GitOps, keep per-site
differences small, and monitor from both inside and outside. Questions?
-->
