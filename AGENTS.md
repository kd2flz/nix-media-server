# Nix Media Server - Agent Instructions

This file is the canonical reference for architecture, conventions, testing, and git workflow in this repository. `CLAUDE.md` is a thin pointer to this file (Claude Code imports it with `@AGENTS.md`); edit this file, not `CLAUDE.md`.

## Repository purpose

NixOS flake that builds and deploys multi-site media servers (Jellyfin or Emby, Audiobookshelf, Wizarr, Caddy, monitoring stack). Hosts pull and apply their own config via **Comin** (GitOps). There is no central deploy pipeline — pushing to the right branch *is* the deploy.

## Quick Command Reference

### Verify / Lint
```bash
nix flake show                    # Verify flake evaluates correctly
nix flake check                   # Run flake checks
nix eval --raw .#nixosConfigurations.<hostname>.config.system.build.toplevel.outPath
```

### Run all tests
```bash
./tests/run-all.sh                # flake check + Node pkg tests + tests/*.sh (same as CI)
scripts/change-impact.sh origin/main HEAD   # reboot/restart impact; exit 2 = reboot-class change
```
Every change needs its own test; see "Testing requirements" below. **Never hardcode hostnames in tests.**

### Dev shell and secrets (run inside `nix develop`)
```bash
nix develop                            # provides age, sops, ssh-to-age; exports SOPS_AGE_SSH_PRIVATE_KEY_FILE from ~/.ssh/sops-admin (plus SOPS_AGE_KEY fallback)
sops secrets/secrets.yaml              # edit
sops updatekeys secrets/secrets.yaml  # re-encrypt after .sops.yaml change
```

### Add and Commit a Host
```bash
git add hosts/<hostname>/default.nix hosts/<hostname>/hardware.nix
# If host keys/secrets changed, also run:
git add .sops.yaml secrets/secrets.yaml
git status --short
git diff --cached --check
nix flake show
nix eval --raw .#nixosConfigurations.<hostname>.config.system.build.toplevel.drvPath
git commit -m "Add <hostname> host configuration"
```
See "Adding a new host" below for the full new-host and SOPS workflow. Stage host files before flake validation; Git-based flakes otherwise omit untracked files.

### Test Without Applying (requires NixOS)
```bash
sudo nixos-rebuild dry-run --flake .#<hostname>
sudo comin eval
```

### Apply Changes (requires NixOS)
```bash
sudo nixos-rebuild test   --flake .#<hostname>   # activate, no bootloader change
sudo nixos-rebuild switch --flake .#<hostname>
```

### Debug Services
```bash
journalctl -u <service> -n 50 --no-pager
journalctl -u comin -n 200 --no-pager
journalctl -u emby-exporter -n 50 --no-pager
podman ps
podman logs <container>
```

### Verify GPU in Emby
```bash
# On the host, while transcoding:
nvidia-smi
# Or check exporter metrics:
curl -s http://127.0.0.1:8097/metrics | grep emby_sessions_hw
```

### Add Emby API key to sops
```bash
nix develop
sops set secrets/secrets.yaml '["emby_api_key_<suffix>"]' '"<key-from-emby-settings>"'
```

## Architecture

### Flake → modules → hosts (auto-discovery)

`flake.nix` does **not** hardcode hosts. It scans `./hosts/`, and any subdirectory containing both `default.nix` and `hardware.nix` is registered as a `nixosConfigurations.<name>` entry. To add a host, create the directory — no flake edit needed.

**The directory name must exactly match `networking.hostName`.** Comin on each machine polls for `nixosConfigurations.<running-hostname>` — a mismatch means the host pulls the wrong (or no) config. Use the machine's actual asset hostname (e.g. `P27691`), not a friendly alias.

Every host gets the same module stack injected automatically:
- `modules/common.nix` — SSH (key-only, no password auth), admin user (no `initialPassword`), daily Nix GC, daily reboot-needed check, Podman, NetworkManager/Avahi, GNOME, `stateVersion`
- `modules/media-server.nix` — the `services.mediaServer.*` option tree (Jellyfin/Emby, Audiobookshelf, Wizarr, Samba, Caddy, Dispatcharr EPG, live-sports-epg, Emby exporter, Nanitor, KACE)
- `modules/monitoring.nix` — `services.monitoring.*` (Prometheus, Grafana, Alertmanager, node/smartctl/blackbox/Comin exporters, optional NVIDIA health exporter, alert rules, dashboards, optional dead-man switch)
- `sops-nix` module with `sops.defaultSopsFile` pre-pointed at `secrets/secrets.yaml`
- `comin` module
- `nanitor-agent` module (from the `nanitor` flake input), exposed via a `nanitorOverlay` that adds `pkgs.nanitor-agent`
- `kace-ampagent` module (from the `kace-ampagent` flake input), registering its own overlay for `pkgs.kace-ampagent`

Host `default.nix` files set hostname, timezone, bootloader, `sops.age.sshKeyPaths`, any per-host
sops secrets, and the `services.mediaServer.*` / `services.monitoring.*` toggles. Bootloader and
GPU specifics are host-level too.

### Comin branch mapping (critical)

`getCominBranch` in `flake.nix` maps each hostname to the git branch it polls:

```nix
getCominBranch = host: if host == "T29769" then "dev" else "main";
```

So `T29769` is the sandbox — pushing to `dev` deploys *only* to T29769; pushing to `main` deploys to every other host. **When adding a new host that should be a sandbox, edit `getCominBranch`.** Otherwise it defaults to `main` (production).

Per-host testing branches (`testing-<hostname>`) are also supported by Comin and trigger `nixos-rebuild test` (activate without bootloader change) — see README "Testing workflow".

### GPU option drives hardware setup

`services.mediaServer.gpu` (enum: `"intel"` / `"nvidia"` / `"none"`, default `"intel"`) is the single knob for hardware transcoding. Setting it:

- **`"intel"`** — adds `intel-media-driver` to `hardware.graphics.extraPackages` (VA-API)
- **`"nvidia"`** — loads the proprietary NVIDIA driver via `services.xserver.videoDrivers`, enables modesetting, adds the Jellyfin/Emby service user to the `video` and `render` groups (required for `/dev/dri` and `/dev/nvidia*` access), and enables `hardware.nvidia-container-toolkit` for Podman GPU passthrough via CDI. `hardware.nvidia.package` defaults to `nvidiaPackages.stable`; Pascal hosts (GTX 10xx) override it with `nvidiaPackages.legacy_580`, and pre-Pascal hosts (GTX 900 or older) use `nvidiaPackages.legacy_470` in the host's `default.nix`.
- **`"none"`** — software transcode only

### BTRFS RAID1 for media storage

For hosts with two drives mirroring `/srv/media`:
- `fileSystems."/srv/media"` in `hardware.nix` with `fsType = "btrfs"` and options `[ "compress=zstd" "autodefrag" "nofail" ]` — the `nofail` flag is critical so the machine boots if a drive is missing
- `services.btrfs.autoScrub` in `default.nix` for monthly integrity checks
- Drive setup is a one-time manual step (`mkfs.btrfs -m raid1 -d raid1 ...`) — see README

### Caddy vhosts are conditionally rendered

`modules/media-server.nix` builds Caddy's `extraConfig` by string-concatenating site blocks gated on each service toggle (`cfg.jellyfin.enable`, `cfg.emby.enable`, `cfg.wizarr.enable`, `cfg.audiobookshelf.enable`, `cfg.dispatcharr.enable`, `config.services.monitoring.enable`). Vhosts use fixed names (`jellyfin`, `emby`, `invites`, `books`, `iptv`, `grafana`) under `${cfg.domainBase}` — note Dispatcharr is `iptv.<domainBase>`, not `dispatcharr.<domainBase>`. The TLS line is `<none>`, `tls internal`, or a provided cert/key depending on `tls.certFile`/`tls.keyFile`/`tls.pkcs12File`/`tlsMode`. If you add a new web-facing service, add its block here — there is no abstraction to extend.

### Nix garbage collection and the stale `system` profile

`modules/common.nix` runs a daily `nix-gc` with `--delete-older-than 10d`. Comin deploys into `/nix/var/nix/profiles/system-profiles/comin-N` and never advances the default `/nix/var/nix/profiles/system` profile, so that profile's install-time generation would stay a permanent GC root (Nix never deletes a profile's current generation, and always keeps the newest generation older than the cutoff). It pins an old closure — old kernel, drivers, and packages such as `rsync` — which store-inventory vulnerability scanners (Nanitor) then report even though the running system is patched.

`systemd.services.nix-gc.preStart` therefore removes the `system` profile (symlink and `system-N-link` generations) before GC, **only** when `/run/current-system` and `/run/booted-system` both resolve, the profile's current generation is neither of them, and no generation link is newer than the retention window (so a `nixos-rebuild switch` or `--rollback` is left alone). It is non-fatal: a failure never blocks GC. Comin's own generations are never touched. Covered by `tests/gc-stale-profile-check.sh`. Retention of N previous Comin generations is a separate concern (age-based GC can leave only the current generation after 10 idle days).

### Nanitor enrollment override (do not remove without checking upstream)

`modules/nanitor-agent-override.nix` uses `lib.mkForce` to replace the upstream `systemd.services.nanitor-agent.preStart`. The upstream module writes the enrollment key as `JWT\nSIGNATURE`, but nanitor-agent v7 requires `JWT\n+\nSIGNATURE`. The override detects keys containing ` + ` and reformats them; keys without the separator pass through unchanged (backward compatible).

It is imported per-host (not globally), currently by every host that enables Nanitor. The upstream issue is tracked at https://github.com/kd2flz/nanitor-agent/issues/9 — only remove this override after confirming the fix is in `flake.lock`.

### Quest KACE AMP agent (`services.mediaServer.kace.*`)

The `kace-ampagent` flake input (`github:kd2flz/kace-ampagent/main`) provides `konea`/`KSchedulerConsole` for SMA-managed inventory/patching, wired into `modules/media-server.nix` as `services.mediaServer.kace.*`, which proxies to the upstream `services.kace-ampagent.*` module options:

- `kace.enable` (bool, default `false`)
- `kace.hostFile` (nullable path, default `null`, **no fallback/shared default across hosts**) — path to a file containing the SMA host, read via `cat` at activation **runtime** by the upstream module rather than interpolated at eval time, so the hostname never enters the Nix store or a `.drv`. Must point at a per-host sops secret.
- `kace.packageUrl` (nullable string, default `null`) — a plain string, not a secret (a public tarball URL bakes into the derivation/`.drv` via `fetchurl` regardless of how it's sourced, so routing it through sops would only force impure eval for no benefit).

**Why `hostFile` has no default, unlike Nanitor's shared `nanitor_enroll_token`/`nanitor_endpoint`:** all current hosts happen to point at the same kbox server (`kbox.ccistack.com`), but a future host could be a different KACE organization/site. Each host should declare its **own** suffixed secret (`kace_host_<host>`, matching the `media_tls_pk12_<suffix>` / `emby_api_key_<suffix>` per-host-suffix convention) rather than a single shared key — copy-pasting the value across hosts today doesn't lock you into sharing it later. The current `P32338` and `T29769` configs both use the legacy `kace_host_t29769` secret; do not copy that pattern to new hosts.

**To add KACE to a host:**
1. Add the secret (run inside `nix develop`):
   ```bash
   sops set secrets/secrets.yaml '["kace_host_<host>"]' '"kbox.example.com"'
   ```
2. In the host's `default.nix`:
   ```nix
   sops.secrets.kace_host_<host> = { mode = "0440"; owner = "root"; group = "root"; };

   services.mediaServer.kace = {
     enable = true;
     hostFile = config.sops.secrets.kace_host_<host>.path;
     packageUrl = "https://.../ampagent-15.1.45.ubuntu.64.tar.gz"; # optional; omit to require a manually-imported tarball (requireFile)
   };
   ```
3. Ensure the host's module header includes `config` in its function args (`{ pkgs, lib, config, ... }:`).

An assertion in `modules/media-server.nix` fails eval with a clear message if `kace.enable = true` but `kace.hostFile` is unset.

### Secrets flow

`secrets/secrets.yaml` is encrypted with age via sops. Each NixOS host with a recipient in `.sops.yaml` decrypts at boot using its `/etc/ssh/ssh_host_ed25519_key` (set per-host as `sops.age.sshKeyPaths`). Adding a new host requires:
1. Append the host's age-converted ssh key to `.sops.yaml`
2. Run `sops updatekeys secrets/secrets.yaml` to re-encrypt the DEK for the new recipient
3. Commit

The host can't decrypt until step 2 runs and the result is pushed. Current caveat: `P32338`
declares sops secrets and `sops.age.sshKeyPaths` but has no matching recipient in `.sops.yaml`;
add its host key recipient and re-run `sops updatekeys` before relying on that host's secrets.

### Adding or replacing a wildcard TLS certificate (PKCS#12)

The module supports two TLS modes for Caddy vhosts, set via `services.mediaServer.tlsMode`:
- `"none"` (default) — plain HTTP (no encryption).
- `"internal"` — Caddy's internal CA, self-signed. Fine for LAN/`.community.int` domains.

`tls.certFile`/`tls.keyFile` or `tls.pkcs12File`/`tls.pkcs12PasswordFile` override the mode with a provided certificate.

For public-facing hosts, use a **wildcard PKCS#12 cert** stored in sops. The module auto-extracts PEM cert+key at boot via the `extract-media-tls` activation script.

**To add a new cert for a host:**

1. **Get a wildcard cert** from your CA in PKCS#12 (`.p12`) format covering `*.your-domain.com`. **Critical: the wildcard (`*.domain.com`) must be in the Subject Alternative Name (SAN), not just the Common Name (CN).** Modern browsers and Android exclusively check the SAN and ignore the CN — a cert with `*.media-bel.ccistack.com` only in the CN will fail for all subdomains. Request both of these in the SAN:
   - `DNS:*.media-bel.ccistack.com`
   - `DNS:media-bel.ccistack.com` (root domain, for direct access)
2. **Base64-encode it and capture the value:**
   ```bash
   CERT_B64=$(base64 -w0 /path/to/cert.p12)
   ```
3. **Add sops secret definitions** in the host's `hosts/<name>/default.nix`. Use the domain suffix as a unique key so each host has its own cert:
   ```nix
   sops.secrets.media_tls_pk12_<suffix> = {   # e.g. media_tls_pk12_hws for media-hws
     mode = "0440";
     owner = "root";
     group = "root";
   };
   sops.secrets.media_tls_pk12_pass = {        # shared password secret
     mode = "0440";
     owner = "root";
     group = "root";
   };
   ```
4. **Wire the secrets** to the module options:
   ```nix
   tls.pkcs12File = config.sops.secrets.media_tls_pk12_<suffix>.path;
   tls.pkcs12PasswordFile = config.sops.secrets.media_tls_pk12_pass.path;
   ```
5. **Store the cert in sops** (run inside `nix develop`):
   ```bash
   sops set secrets/secrets.yaml '["media_tls_pk12_<suffix>"]' '"'"$CERT_B64"'"'
   ```
   If the password is different from other hosts, add it too:
   ```bash
   sops set secrets/secrets.yaml '["media_tls_pk12_pass"]' '"your-password"'
   ```

**Secret naming convention:** Use `media_tls_pk12_<suffix>` for each host's base64-encoded cert (e.g., `media_tls_pk12_hws`) and a shared `media_tls_pk12_pass` if the password is common. `P27691` still uses the legacy unsuffixed `media_tls_pk12` secret; new hosts should use a suffixed key. If a host has a unique password, create a host-specific password secret too.

**To verify extraction works locally:**
```bash
nix develop --command bash -c '
  SECRET_KEY="media_tls_pk12_<suffix>"   # e.g. media_tls_pk12_hws
  b64=$(sops decrypt --extract "[\"$SECRET_KEY\"]" secrets/secrets.yaml 2>/dev/null)
  echo "$b64" | base64 -d > /tmp/test_cert.p12
  openssl pkcs12 -in /tmp/test_cert.p12 -passin pass:your-password -nokeys -out /tmp/test_cert.pem
  openssl x509 -in /tmp/test_cert.pem -noout -subject -dates
  echo "--- SAN ---"
  openssl x509 -in /tmp/test_cert.pem -noout -ext subjectAltName
'
```
Verify the SAN contains `DNS:*.your-domain.com` — if it's missing, the cert will fail for subdomains on Android and modern browsers.

**To deploy:** Commit, push to the appropriate branch (see Git workflow), and comin auto-deploys. On the host, the `extract-media-tls` activation script runs before systemd starts and places the cert at `/var/lib/caddy/tls/cert.pem` and key at `/var/lib/caddy/tls/key.pem`. Caddy picks them up automatically.

### Emby Prometheus session exporter

When `emby.enable = true` and `emby.apiKeyFile` is set, a Python exporter runs as `emby-exporter.service` that polls the Emby API every 15s and serves Prometheus metrics on `127.0.0.1:8097/metrics`.

**Metrics exposed:**
- `emby_sessions_total` — total active sessions
- `emby_sessions_playing` — sessions currently playing
- `emby_sessions_transcoding` — sessions being transcoded
- `emby_sessions_hw_decode` / `emby_sessions_hw_encode` — hardware codec usage
- `emby_session_info` — per-session labels (user, device, client, device ID, per-session transcode/HW flags)

**To set up:**

1. In the Emby web UI, go to **Settings → Advanced → API Keys** and create a new key.
2. Store it in sops using a host-specific suffix (e.g. `_hws` for media-hws):
   ```bash
   nix develop
   sops set secrets/secrets.yaml '["emby_api_key_<suffix>"]' '"<your-api-key>"'
   ```
3. In the host's `default.nix`, add the secret definition:
   ```nix
   sops.secrets.emby_api_key_<suffix> = {
     mode = "0440";
     owner = "root";
     group = "root";
   };
   ```
4. Wire it to the module:
   ```nix
   services.mediaServer.emby.apiKeyFile = config.sops.secrets.emby_api_key_<suffix>.path;
   ```

A Grafana dashboard **"Emby Sessions"** is auto-provisioned with panels for sessions, transcoding, HW codec stats, and a session table.

### Dispatcharr EPG (grabber + reconciler)

`packages/iptv-org-epg/channels.xml` is a curated channel list mounted into a pinned `ghcr.io/iptv-org/epg` OCI container (`services.mediaServer.dispatcharr.epgGrabber.*`, `podman-iptv-org-epg`) that serves `guide.xml` on loopback for Dispatcharr to import as a declarative XMLTV source. `packages/dispatcharr-epg-sync/` (`dispatcharr.epgSync.*`, `dispatcharr-epg-sync.service/timer`) is a pure-ESM Node reconciler that ensures the local grabber source is registered in Dispatcharr and corrects only known-bad `epg_data_id` mappings from `data/channel-map.json` (idempotent; never overwrites correct mappings). Profile-scoping and RSN/dummy fallbacks are out of scope. **Privacy:** never commit upstream provider identity (names, account URLs, Dispatcharr account names) — refer to “the upstream provider”.

### live-sports-epg (dynamic sports XMLTV generator)

`packages/live-sports-epg/` is a standalone Node.js package (pure ESM, no npm dependencies) that turns a dynamic live-sports M3U playlist into XMLTV EPG data for Dispatcharr. It periodically downloads the configured M3U, filters to `Live-Games` entries, matches each stream (e.g. `"Reds @ Cubs-A"`) against ESPN's free public scoreboard API using a curated team-alias table plus fuzzy matching, and writes a valid XMLTV file — served on an HTTP port and/or to disk. Matched-but-not-yet-started games get an "Upcoming:" placeholder programme filling the gap to kickoff so the guide grid never shows a blank slot. It also now emits appropriate team logos (home team for home feed, away team for away feed) for each channel and programme, and appends the broadcast feed type (e.g. `(Away Broadcast)`) to programme titles. See `packages/live-sports-epg/README.md` for the full design and `node --test packages/live-sports-epg/test/*.test.js` to run its unit/integration tests. The real systemd wiring is covered by the offline NixOS VM check `checks.<system>.live-sports-epg-e2e` (`nix build .#checks.x86_64-linux.live-sports-epg-e2e`), which serves a fixture M3U + stubbed ESPN API on loopback via the `ESPN_BASE_URL` override.

Enabled via `services.mediaServer.liveSportsEpg` in `modules/media-server.nix`. It runs as a plain systemd service (`live-sports-epg.service`, user `live-sports-epg`) — no container — since the package has no compiled dependencies. A oneshot `live-sports-epg-env.service` renders the sops-backed M3U URL into `/run/live-sports-epg/env` before the main service starts.

**Important:** the M3U URL must point at **Dispatcharr's own M3U export**
(`http://127.0.0.1:9191/output/m3u/<profile>?tvg_id_source=tvg_id`), *not*
the upstream IPTV provider URL directly. If `live-sports-epg` polls the
provider independently of Dispatcharr's own M3U refresh, some providers
throttle/truncate one of the two concurrent requests, and Dispatcharr then
wipes channel groups thinking the truncated list is authoritative. See the
"Deploying alongside Dispatcharr" section in
`packages/live-sports-epg/README.md` for the full explanation.

**To set up on a new host:**

1. In Dispatcharr, create a channel profile (e.g. "Live Games") scoped to
   just the auto-synced live-game channels, and lower that M3U account's
   `refresh_interval` to something reasonably fast (e.g. 15 minutes) since
   it's now the floor on how quickly new games get discovered/EPG'd.
2. Store the resulting URL in sops (loopback-only, no credentials, but
   kept as a secret for tamper-resistance):
   ```bash
   nix develop
   sops set secrets/secrets.yaml '["live_sports_m3u_url"]' \
     '"http://127.0.0.1:9191/output/m3u/Live%20Games?tvg_id_source=tvg_id"'
   ```
3. In the host's `default.nix`, declare the secret and enable the module:
   ```nix
   sops.secrets.live_sports_m3u_url = {
     mode = "0440";
     owner = "root";
     group = "root";
   };

   services.mediaServer.liveSportsEpg = {
     enable = true;
     m3uUrlFile = config.sops.secrets.live_sports_m3u_url.path;
   };
   ```
4. Point Dispatcharr's EPG source at `http://127.0.0.1:8098/epg.xml` (default `listenPort`) on the same host.

**Options** (all under `services.mediaServer.liveSportsEpg`): `listenHost` (default `127.0.0.1`), `listenPort` (default `8098`), `refreshMinutes` (default `5`), `lookAheadDays` (default `7`), `sports` (default all supported leagues), `upcoming` (default `true`), `upcomingMaxHours` (default unset = no cap), `logLevel` (default `info`).

Uses one M3U provider per host by design — if a host needs to aggregate multiple sports IPTV providers, wire multiple instances of the systemd service manually rather than extending this module (matches the package's stated single-tenant limitation).

## Key Services

| Service | Port | Notes |
|---------|------|-------|
| Jellyfin | 8096 | Media server (video/music), when enabled |
| Emby | 8096 | Podman container, alternative to Jellyfin; exporter on 8097 |
| Audiobookshelf | 13378 | Audiobook server |
| Wizarr | 5690 | Invitation management |
| Dispatcharr | 9191 | IPTV stream manager, when enabled |
| live-sports-epg | 8098 | XMLTV generator, when enabled |
| Caddy | 80/443 | Reverse proxy |
| Grafana | 3000 | Dashboards (loopback only) |
| Prometheus | 9001 | Metrics (loopback only) |
| Alertmanager | 9093 | Loopback only; not the main Grafana alert path |
| Comin exporter | 4243 | Loopback metrics |
| Comin | — | GitOps agent |

## Conventions worth knowing

- New module options go under `services.mediaServer.<name>.enable` (and friends) in `modules/media-server.nix`, then implementation in the same file's `config` block. Don't create one-module-per-service unless it's substantial — the existing module is intentionally a single grab-bag.
- Wizarr uses a local Podman-based implementation here; it is gated with `lib.mkIf (cfg.wizarr.enable && !(config.services.wizarr.enable or false))` so it disengages if an upstream module is enabled.
- Grafana alerts are managed declaratively under `services.grafana.provision.alerting.rules.settings` in `modules/monitoring.nix`; Prometheus Alertmanager is enabled on loopback with an empty default receiver, so it is not the main alert path. Datasource UID `PBFA97CFB590B2093` is hardcoded — reuse it when adding rules.
- Grafana binds to `127.0.0.1:3000` (loopback only); Caddy proxies it externally. `admin_password` and `secret_key` are read from sops secrets via Grafana's `$__file{}` config interpolation.
- Media directories (`/srv/media/{music,video,audiobooks}`) are created manually one-time per host (see README); the module also declares tmpfiles rules for those paths so they can be recreated if missing.

## Code Style

- 2-space indentation throughout
- Module options under `services.<name>.<option>`
- `lib.mkIf` / `lib.mkEnableOption` for conditionals and boolean flags
- Section headers: `########################################`

## Adding a new host (step-by-step)

### 1. Prepare the host

- Install NixOS, ensure SSH host key exists at `/etc/ssh/ssh_host_ed25519_key`
- Run `nixos-generate-config` on the host and capture `hardware-configuration.nix`
- Get the host's age key: `sudo cat /etc/ssh/ssh_host_ed25519_key.pub | ssh-to-age`
- If using BTRFS media RAID: format drives (`mkfs.btrfs -L media -m raid1 -d raid1 ...`), note the UUID from `blkid`

### 2. Create host files

Create `hosts/<hostname>/` with two files:

**`hardware.nix`** — paste the `nixos-generate-config` output. Add `/srv/media` if using BTRFS RAID:
```nix
fileSystems."/srv/media" =
  { device = "UUID=<btrfs-uuid>";
    fsType = "btrfs";
    options = [ "compress=zstd" "autodefrag" "nofail" ];
  };
```

**`default.nix`** — set these options (include `config` in the function args, e.g. `{ pkgs, lib, config, ... }:`, if you wire up KACE or per-host sops secrets):
```nix
networking.hostName = "<hostname>";       # must match directory name
time.timeZone = "America/New_York";
boot.loader.systemd-boot.enable = true;   # or grub for legacy BIOS
sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
services.monitoring.enable = true;
# services.monitoring.enableDeadManSwitch = true; # requires deadManURLFile below
# services.monitoring.deadManURLFile = config.sops.secrets.deadman_url_<host>.path;
services.mediaServer = {
  enable = true;
  domainBase = "<domain>";                # base domain, e.g. "media.example.com"
  tlsMode = "internal";
  gpu = "intel";                          # or "nvidia" or "none"
  paths = { root = "/srv/media"; ... };
  audiobookshelf.enable = true;
  jellyfin.enable = true;                 # or set to false and use emby.enable = true
  emby.enable = false;                    # set to true to use Emby instead of Jellyfin
  wizarr.enable = true;
  nanitor.enable = true;
};
```
For KACE, see "Quest KACE AMP agent" above — it needs its own per-host sops secret (`kace_host_<host>`), there is no shared default. The dead-man switch is optional: the service/timer exist only when both `enableDeadManSwitch` and `deadManURLFile` are set.

For NVIDIA GPUs, add `nixpkgs.config.cudaCapabilities` (match existing hosts or run `nvidia-smi --query-gpu=compute_cap`). The module auto-enables `hardware.nvidia-container-toolkit` for Podman GPU passthrough. Pascal cards use `nvidiaPackages.legacy_580`; pre-Pascal cards use `nvidiaPackages.legacy_470`.

For wildcard TLS, add `sops.secrets.media_tls_pk12_<suffix>` using a host-specific suffix and wire to `tls.pkcs12File`/`tls.pkcs12PasswordFile`. See "Adding or replacing a wildcard TLS certificate" below.

### 3. Register the host's age key

Append the host's age recipient and add it to the existing recipient list in `.sops.yaml` (do not replace the admin or other hosts):
```yaml
keys:
    - &admin ssh-ed25519 AAAAC3...       # existing admin recipient
    - &<hostname> <age-key>             # new host
creation_rules:
    - path_regex: secrets/[^/]+\.yaml$
      key_groups:
          - age:
                - *admin
                - *<hostname>           # add alongside existing host recipients
```

Re-encrypt secrets: `sops updatekeys secrets/secrets.yaml` (inside `nix develop`)

### 4. Stage, validate, and commit the host

Git-based flakes only include tracked files. Stage the new host files before asking Nix to discover the host; otherwise commands such as `nix flake show` or `nixos-rebuild` may report that the configuration does not exist.

```bash
git add hosts/<hostname>/default.nix hosts/<hostname>/hardware.nix
# If the host's age key or secrets changed, stage both SOPS files too:
git add .sops.yaml secrets/secrets.yaml

git status --short
git diff --cached --check
nix flake show
nix eval --raw .#nixosConfigurations.<hostname>.config.system.build.toplevel.drvPath
git commit -m "Add <hostname> host configuration"
```

Review the staged changes before committing. `secrets/secrets.yaml` must remain SOPS-encrypted; never stage plaintext secret values. Include any other files required by the host in the commit, such as a sandbox branch mapping change in `flake.nix`. After committing, complete the remaining setup and deploy in step 7; pushing to the appropriate branch triggers Comin deployment.

### 5. On the host, create mount points

```bash
sudo mkdir -p /srv/media /nix /home /boot
```

NixOS mounts existing BTRFS subvolumes/partitions at these paths — it does not create them.

### 6. DNS

Add a CNAME: `<domain-base>` → `<hostname>` (pointing to the host's IP).

### 7. Deploy

Push to the appropriate branch (`main` for production, `dev` for T29769 sandbox). Comin auto-deploys.

### 8. Verify

- `nix flake show` — confirm the new host appears in `nixosConfigurations`
- On the host: `mount | grep /srv/media` and `btrfs filesystem usage /srv/media`


## Testing requirements

Run everything with `./tests/run-all.sh` (CI runs the same script). It runs `nix flake check`, Node package tests (live-sports-epg, dispatcharr-epg-sync), and every `tests/*.sh` harness. **Every change must ship with the test that would have caught the failure it guards against**, in the same PR.

| If you add or change... | You must also... |
|---|---|
| A module option or a per-host toggle that adds/removes units, probes, alerts, or timers | Add a row to `tests/static-config.sh` that asserts the new wiring from the host's own config (`want` derived from the option, `got` from the evaluated config). |
| A systemd service/timer script with real logic (shell in a `script = ''...''`) or a `scripts/*.sh` helper | Add a harness in `tests/<name>-check.sh` that extracts the script with `nix eval --raw` or points `CHANGE_IMPACT_REPO` at a throwaway git repo, swaps store paths/state dirs for stubs, and asserts each branch (see `reboot-check.sh`, `nvidia-check.sh`, `change-impact-check.sh`). |
| `packages/live-sports-epg` code | Add or extend a `test/*.test.js` case (`node --test test/*.test.js`), including the failure path (upstream down, empty input, no cache). If the change affects the systemd wiring or generated XMLTV, extend `tests/live-sports-epg-e2e.nix` (fixture M3U + stubbed ESPN) too. |
| A new Grafana alert or Prometheus probe | Cover it in `static-config.sh`; the alert must say what happens on no data / stale data (`noDataState`), not only on a bad value. |
| Anything that can change the kernel, initrd, kernel modules, or NVIDIA driver (`flake.lock`, `hardware.nvidia`, `boot.*`) | Nothing to add: `scripts/change-impact.sh` flags it on the PR and the `deploy-impact` check holds the merge until the `approved-for-downtime` label is added. Read the report before merging. |
| A new host (`hosts/<name>/`) | Nothing to add: `static-config.sh` and `change-impact.sh` discover hosts from the flake. If the host needs a toggle the tests do not model yet, extend the test. |
| A bug fix | Add a regression test that fails without the fix. |

Rules for tests:

- **Never hardcode hostnames.** Discover hosts with `nix eval --raw .#nixosConfigurations --apply 'x: builtins.concatStringsSep " " (builtins.attrNames x)'`, or pick the first host that has the feature (see `nvidia-check.sh`). Derive expectations from the host's config.
- Tests must be **eval-only or stubbed**: no network, no real GPU, no root, no reboot.
- A new `tests/*.sh` harness must be executable and exit non-zero on failure; `run-all.sh` picks it up automatically.
- Things the tests cannot cover (kernel/driver behaviour, container image changes on `:latest`, whether `switch-to-configuration` succeeds) must be verified on T29769 via `dev` before the `dev` → `main` PR, and noted in the PR description.

## Git workflow

**Agents never push or merge to `main`.** All agent changes land on `dev`; production is promoted only by raising a `dev` → `main` GitHub pull request. The `main` references below describe manual/human deployment, not agent actions.

- Push to `dev` → T29769 only.
- Push to `main` → all other hosts.
- Use `Refs #<issue>` in commits to reference without closing. Only use `Closes #<issue>` when the user explicitly asks. Never close issues proactively.

### Agent change workflow (mandatory)

When the agent proposes a code change:

1. **Ask first.** Do not comment on GitHub issues, close issues, merge, or push code without the user's explicit approval.
2. **Branch before editing.** Before making any file changes, create a feature branch named `<initials>/<descriptive-slug>` (e.g. `dr/fix-audiobookshelf-cert-chain`). **Always branch from `dev`.** Agents must never branch from, commit to, merge into, or push `main` — production reaches `main` only through a `dev` → `main` pull request.
3. **Commit incrementally.** Commit each logical change individually to the feature branch. Use `Refs #<issue>` in commit messages when relevant. Never include secrets or passwords in plaintext in commit history.
4. **Present for review — mandatory gate.** The agent must stop and obtain the user's explicit approval before merging OR pushing any change. This is a hard gate with no exceptions: it applies to every change, including bug fixes, one-line corrections, and documentation edits, not just features. Approval for one change never authorizes the next. Present a review block:
   - Branch name and base branch
   - Prettified diff: pipe `git diff <base>...HEAD` through `diff-so-fancy` (available via `nix run nixpkgs#diff-so-fancy`)
   - A bullet-point summary of what changed and why
   - Ask explicitly for approval before proceeding
5. **Squash before merge.** Once approved, rebase-edit history so all feature-branch commits are squashed into a single descriptive commit message. Then merge to the target branch.
6. **Clean up after merge.** Once the feature branch is merged, delete the local copy (`git branch -d <branch>`). Never push feature branches to the remote — they exist locally only until merged.
7. **Never merge or push to the target branch without explicit per-change approval.** Only merge your feature branch after the user has approved that specific change.
8. **Promotion to `main` is via GitHub PR, never local.** After a feature branch is merged into `dev` and pushed, raise a GitHub pull request `dev` → `main` to deploy to production hosts. Never run a local merge into `main`, and never run `git push origin main`.


### PR checks and reboot gate

`.github/workflows/pr-checks.yml` runs on PRs targeting `main` or `dev`:

- `tests`: `nix flake check`, Node package tests, and `tests/*.sh`.
- `deploy-impact`: runs `scripts/change-impact.sh <base> <head>`, which evals every host at the head revision and the PR's merge base (no builds) and posts a PR comment listing, per host, whether kernel/initrd/kernel-modules/NVIDIA userspace changed (**reboot required**), which systemd units will restart, and whether `.sops.yaml`/`secrets/` changed. If any host needs a reboot the check **fails** until the PR carries the `approved-for-downtime` label; add it only when a maintenance window is agreed. Service restarts and secrets changes are warnings only.

To make this a hard gate, require both checks in the `main` branch-protection rules. Run the report locally with `scripts/change-impact.sh origin/main HEAD` (exit 2 = reboot-class change).

## Documentation

- `README.md` and `AGENTS.md` are the canonical docs; keep them in sync.
- `docs/nix-media-server-presentation.md` is a MARP deck summarising the same
  architecture. **Keep it up to date alongside the other docs** — when you add,
  remove, or rename a module, host, service, secret, or option, update the deck
  in the same change so it does not drift.
- Render it with `npx @marp-team/marp-cli docs/nix-media-server-presentation.md -o /tmp/deck.html`.

## Common mistakes to avoid

- **Do not "fix" problems that were already fixed.** Check `git log` and verify the current state of the file, not just the issue body. The issue body is a snapshot; the codebase may have already moved.
- **Understand the architecture before touching firewall/networking.** Caddy reverse-proxies all web services on localhost. Opening firewall ports for a service is only needed for direct client connections, not for proxied access through Caddy on ports 80/443. The module opens Emby/Wizarr/live-sports-epg ports directly in `network.firewall.allowedTCPPorts`; upstream `openFirewall` options already handle Jellyfin/Audiobookshelf. Do not duplicate those upstream ports.
- **Do not guess.** If the root cause is unclear, ask the user rather than making assumptions.
