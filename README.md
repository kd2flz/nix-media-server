# Nix Media Server

This project provides a reusable, multi-site media server configuration using **NixOS**, featuring **Jellyfin** (or **Emby** as an alternative), **Audiobookshelf**, and **Caddy**.

Adding a new host? See [Adding a New Host](#adding-a-new-host).

## AI Disclaimer
This project was created with lots of help from AI.

***

## Features

*   **Jellyfin**: Free and open-source media system for managing and streaming video and music.
*   **Emby**: Alternative media server (container-based, use instead of Jellyfin).
*   **Audiobookshelf**: Self-hosted audiobook and podcast server.
*   **Wizarr**: Invitation management for media servers.
*   **Caddy**: Main web ingress for HTTP services, with optional internal or wildcard TLS; some media services also listen on the host directly.
*   **Dispatcharr**: Optional IPTV stream manager.
*   **Monitoring**: Prometheus + Grafana + Alertmanager + exporters, with per-host dashboards and declarative alerts.
*   **Configurable Media Paths**: Define root, music, video, and audiobook directories.
*   **SAMBA File Sharing**: Enable file sharing over SMB (for managing media files).
*   **OpenSSH**: Secure remote access (key-only, password auth disabled).
*   **Declarative Configuration**: Manage your media server infrastructure with Nix Flakes.
*   **SOPS Nix**: Manage secrets securely with SOPS.
*   **Comin**: GitOps pull-based deployment — push to Git, hosts apply automatically.
*   **Hardware transcoding**: Intel VA-API or NVIDIA NVENC/NVDEC for Jellyfin or Emby (Emby also gets Podman GPU passthrough).

***

## Configuration

The core media server configuration lives in:

    modules/media-server.nix

You can customize its behavior using these options:

*   `services.mediaServer.enable`  
    Enable or disable the entire media server stack. *(Default: `false` — must be explicitly enabled in each host's `default.nix`)*

*   `services.mediaServer.domainBase`  
    Base domain for Caddy vhosts (e.g., `yourdomain.com`, producing `jellyfin.yourdomain.com`).
    *(Default: `media.ccistack.com`, an internal example domain; override it for your site.)*

*   `services.mediaServer.tlsMode`  
    TLS mode for Caddy:
    *   `"none"` → HTTP only
    *   `"internal"` → Caddy's internal CA  
        *(Default: `"none"`)*

*   `services.mediaServer.tls.certFile`  
    Full-chain PEM certificate file for Caddy. Set together with `tls.keyFile` to replace Caddy's `tls internal` with a provided certificate.

*   `services.mediaServer.tls.keyFile`  
    Private key PEM file. Typically a sops-nix decrypted path.

*   `services.mediaServer.tls.pkcs12File`  
    Path to a PKCS#12 (.p12) wildcard certificate. Automatically extracts PEM cert+key at boot and overrides `tls.certFile`/`tls.keyFile`.

*   `services.mediaServer.tls.pkcs12PasswordFile`  
    Path to a file containing the PKCS#12 password. Used together with `tls.pkcs12File`.

*   `services.mediaServer.paths`  
    Define media library paths:
        root       = /srv/media
        music      = /srv/media/music
        video      = /srv/media/video
        audiobooks = /srv/media/audiobooks

*   `services.mediaServer.audiobookshelf.enable`  
    Enable or disable the native Audiobookshelf service. *(Default: `true`)*

*   `services.mediaServer.jellyfin.enable`  
    Enable or disable Jellyfin service. *(Default: `true`)*

*   `services.mediaServer.emby.enable`  
    Enable or disable Emby media server (alternative to Jellyfin). *(Default: `false`)*

*   `services.mediaServer.emby.apiKeyFile`
    Path to a file containing an Emby API key. With `emby.enable = true`, setting it enables `emby-exporter.service`, which serves Prometheus metrics on `127.0.0.1:8097/metrics`. *(Default: `null`)*

*   `services.mediaServer.dispatcharr.enable`
    Enable or disable Dispatcharr. *(Default: `false`)*

### Emby Automatic Updates

Every Emby-enabled host automatically checks `docker.io/emby/embyserver:latest`
on Sundays at 04:00 local time, with up to 15 minutes of randomized delay.
Podman's native auto-update restarts Emby only when the registry image changes.
Other containers are not opted into auto-update by this configuration.
Missed update windows are skipped rather than run immediately at the next boot.

A failed image pull leaves the running container untouched. Podman attempts to
restore the previous image if the updated systemd service fails to start, but
this is not an Emby application-health check and cannot undo database migrations.
Keep backups of `/var/emby/config`; updates can interrupt active streams.

After deployment, inspect the schedule and update results on the host:

```bash
systemctl list-timers podman-auto-update.timer
sudo journalctl -u podman-auto-update.service -n 50 --no-pager
sudo podman auto-update --dry-run
```

***

### Example Host Configuration

Each host has its own configuration under `hosts/`:

    hosts/<hostname>/default.nix
    hosts/<hostname>/hardware.nix

*   `default.nix` → Hostname, timezone, bootloader, sops host key, per-host secrets, and service toggles.
*   `hardware.nix` → Generated by `nixos-generate-config` for disks, filesystems, and bootloader.

Shared settings (SSH hardening, admin user, Podman, Nix GC, GNOME, auto-reboot) live in:

    modules/common.nix

***

## Deployment

1.  **Clone the repository**:
    ```bash
    git clone https://github.com/<your-org>/nix-media-server.git
    cd nix-media-server
    ```

2.  **Create your host configuration** (see [Adding a New Host](#adding-a-new-host)):
    ```bash
    mkdir hosts/my-server
    sudo nixos-generate-config --show-hardware-config > hosts/my-server/hardware.nix
    # Then write hosts/my-server/default.nix for this host.
    ```

3.  **Host discovery**:
    No `flake.nix` edit is needed to register a host. The flake auto-discovers directories under `hosts/` that contain both `default.nix` and `hardware.nix`; the directory name must match `networking.hostName`. Stage new files with Git before running flake commands, because Git-based flakes omit untracked files.

4.  **Build and deploy** (on the target NixOS machine):
    ```bash
    sudo nixos-rebuild switch --flake .#my-server
    ```
    Human operators and agents should push to `dev` and promote changes through a `dev` → `main` PR. After approval, merge the PR into `main`; Comin then picks up the changes and deploys them automatically.

***

## Project Structure

*   `flake.nix` → Main Nix Flake entry point; auto-discovers hosts and injects the shared module stack.
*   `modules/media-server.nix` → `services.mediaServer.*`: Jellyfin/Emby, Audiobookshelf, Wizarr, Samba, Caddy, Dispatcharr, Nanitor, KACE.
*   `modules/monitoring.nix` → `services.monitoring.*`: Prometheus, Grafana, exporters, alerts, dashboards, optional dead-man switch.
*   `modules/common.nix` → SSH hardening, admin user, Podman, Nix GC, GNOME, auto-reboot.
*   `sops-nix` → Secrets decryption from `secrets/secrets.yaml` via host SSH keys.
*   `comin` → Pull-based GitOps agent.
*   `hosts/` → Host-specific configs:
    *   `hosts/<hostname>/default.nix` → Hostname, timezone, bootloader, sops host key, per-host secrets, and service toggles.
    *   `hosts/<hostname>/hardware.nix` → Disks, filesystems, and bootloader.
*   `packages/` → Node/Python helpers for the Emby exporter.
*   `tests/` → Static config checks, script harnesses, and the CI-equivalent runner.
*   `scripts/change-impact.sh` → Reboot/restart impact report used by PR checks.

***

## Development Shell

This project includes a dev shell with tools for managing the configuration:

```bash
# From a local clone
nix develop

# From anywhere (remote machines, fresh clone)
nix develop github:kd2flz/nix-media-server --extra-experimental-features flakes --extra-experimental-features nix-command
```

**Included tools:**
- `age` - Age encryption tool
- `sops` - Secrets OPerationS (edit encrypted files)
- `ssh-to-age` - Convert SSH keys to age format

***

## Secrets Management (sops-nix)

This project uses sops-nix for secrets management. Secrets are stored encrypted in `secrets/secrets.yaml` and decrypted at boot time using each host's SSH host key, provided that host has a recipient in `.sops.yaml`.

### Getting Your Personal Editing Key

To edit secrets, your personal key must be listed in `.sops.yaml`. This repo uses an
`ssh-ed25519 ...` recipient for the admin key and `age1...` recipients for host keys.

```bash
# Enter dev shell first
nix develop

# For an ssh-ed25519 recipient, copy the public key itself:
cat ~/.ssh/id_ed25519.pub

# For an age recipient, derive it from the private key:
ssh-to-age -private-key -i ~/.ssh/id_ed25519
```

`nix develop` exports `SOPS_AGE_SSH_PRIVATE_KEY_FILE=$HOME/.ssh/sops-admin` so sops can
decrypt through the existing SSH recipient. Add or replace the `&admin` recipient in
`.sops.yaml`, then re-encrypt with `sops updatekeys secrets/secrets.yaml`.

### Editing Secrets

```bash
# Enter dev shell
nix develop

# Edit secrets (decrypts, opens editor, re-encrypts on save)
sops secrets/secrets.yaml
```

The encrypted file can be safely committed to git.

### Re-encrypting for New Keys

When you add a new host key to `.sops.yaml`, re-encrypt the secrets so the new host can decrypt them:

```bash
nix develop

# Re-encrypt all secrets files so new keys can decrypt
find secrets/ -name "*.yaml" -exec sops updatekeys {} \;
```

Or for a single file:
```bash
sops updatekeys secrets/secrets.yaml
```

The `updatekeys` command reads `.sops.yaml` and re-encrypts the data encryption key for all listed recipients.

### Verify Configuration

```bash
nix flake show
sudo nixos-rebuild switch --flake .#new-hostname
```

****

## Adding a New Host

**Important:** The directory name under `hosts/` **must exactly match the machine's NixOS hostname** (`networking.hostName`). Comin matches the running machine's hostname to `nixosConfigurations.<name>` at deployment time. A mismatch means the host pulls the wrong config.

1. **Create the host directory** (use the machine's actual hostname):
   ```bash
   mkdir hosts/<hostname>
   ```

2. **Generate hardware configuration** on the target machine:
   ```bash
   sudo nixos-generate-config --show-hardware-config > hosts/<hostname>/hardware.nix
   ```

3. **Create `hosts/<hostname>/default.nix`** with the host-specific settings:
   ```nix
   { pkgs, lib, config, ... }:
   {
     imports = [ ../../modules/nanitor-agent-override.nix ];

     networking.hostName = "<hostname>";
     time.timeZone = "America/New_York";
     boot.loader.systemd-boot.enable = true; # or grub for legacy BIOS
     sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];

     services.monitoring.enable = true;
     # Optional heartbeat; requires both the toggle and a URL file secret.
     # services.monitoring.enableDeadManSwitch = true;
     # services.monitoring.deadManURLFile = config.sops.secrets.deadman_url_<hostname>.path;

     services.mediaServer = {
       enable     = true;
       domainBase = "<hostname>.yourdomain.com";
       tlsMode    = "internal";
       gpu        = "intel";     # or "nvidia" or "none"
       audiobookshelf.enable = true;
       jellyfin.enable       = true;  # or set to false and use emby.enable = true
       emby.enable           = false; # set to true to use Emby instead of Jellyfin
       wizarr.enable         = true;
       samba.enable          = true;
       nanitor.enable        = true;
     };
   }
   ```

   If using KACE, Emby metrics, a wildcard TLS certificate, or a dead-man switch,
   add the matching `sops.secrets.*` definitions and wire them to the module options
   (see `AGENTS.md` for per-host secret conventions).

4. **Configure the GPU** (set `services.mediaServer.gpu`):
   - `"intel"` — adds `intel-media-driver` for VA-API (most workstations/servers)
   - `"nvidia"` — loads the proprietary NVIDIA driver, adds the Jellyfin/Emby service user to `video`/`render`, and enables Podman GPU passthrough. For Pascal cards (GTX 10xx), override `hardware.nvidia.package` with `nvidiaPackages.legacy_580`; for pre-Pascal (GTX 900 or older), use `nvidiaPackages.legacy_470`.
   - `"none"` — software transcoding only

5. **Set up BTRFS RAID1 media storage** (if using two drives for redundancy):

   On the machine, format both drives as a single mirrored BTRFS volume:
   ```bash
   # Find disk IDs (use by-id, not /dev/sdX which can change on reboot)
   ls /dev/disk/by-id/ | grep -v part

   # Format as BTRFS RAID1 (mirrors both data AND metadata)
   mkfs.btrfs -L media -m raid1 -d raid1 \
     /dev/disk/by-id/<drive1> /dev/disk/by-id/<drive2>

   # Get the UUID
   blkid | grep 'LABEL="media"'
   ```

   Add the mount to `hardware.nix`:
   ```nix
   fileSystems."/srv/media" = {
     device  = "UUID=<uuid-from-blkid>";
     fsType  = "btrfs";
     options = [ "compress=zstd" "autodefrag" "nofail" ];
   };
   ```

   Add a monthly scrub (integrity check) to `default.nix`:
   ```nix
   services.btrfs.autoScrub = {
     enable      = true;
     interval    = "monthly";
     fileSystems = [ "/srv/media" ];
   };
   ```

   If a drive fails later, replace it online (no downtime):
   ```bash
    btrfs replace start /dev/disk/by-id/<old-drive> /dev/disk/by-id/<new-drive> /srv/media
   ```

6. **(Optional) Override Comin branch** — by default all new hosts track `main`. To make a host track `dev` instead (sandbox), edit `getCominBranch` in `flake.nix`.

7. **Add the host to sops-nix** (see Secrets Management below).

8. **Stage, validate, and commit the host configuration**. Stage only the files for this host and any related SOPS changes; do not use `git add -A`, which can include unrelated work:
  ```bash
  git add hosts/<hostname>/default.nix hosts/<hostname>/hardware.nix
  # If the host key or secrets changed, also stage the SOPS files:
  git add .sops.yaml secrets/secrets.yaml

  git status --short
  git diff --cached --check
  nix flake show
  nix eval --raw .#nixosConfigurations.<hostname>.config.system.build.toplevel.drvPath
  ```

  Review the staged changes and confirm `secrets/secrets.yaml` is still SOPS-encrypted, then commit:
  ```bash
  git commit -m "Add <hostname> host configuration"
  ```
  If `.sops.yaml` or `secrets/secrets.yaml` changed, include those files in this same commit. After the remaining setup is complete, follow the deployment instructions below to push to the appropriate branch.

***

### Adding a Wildcard TLS Certificate (PKCS#12)

To serve all vhosts with a wildcard certificate instead of plain HTTP or Caddy's internal CA:

1. **Request a wildcard cert** from your CA for `*.your.domain`. Ensure the **SAN (Subject Alternative Name)** includes both `DNS:*.your.domain` and `DNS:your.domain` — modern browsers ignore the CN and only check the SAN.

2. **Add sops secret definitions** to your host config using a host-specific suffix:
   ```nix
   sops.secrets.media_tls_pk12_<suffix> = {   # e.g. media_tls_pk12_hws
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

3. **Set the pkcs12 options** in the mediaServer config:
   ```nix
   services.mediaServer = {
     tls.pkcs12File = config.sops.secrets.media_tls_pk12_<suffix>.path;
     tls.pkcs12PasswordFile = config.sops.secrets.media_tls_pk12_pass.path;
   };
   ```

4. **Base64-encode and store in sops** (run inside `nix develop`):
   ```bash
   CERT_B64=$(base64 -w0 your-cert.p12)
   sops set secrets/secrets.yaml '["media_tls_pk12_<suffix>"]' '"'"$CERT_B64"'"'
   ```
   If the password differs from other hosts, store it too:
   ```bash
   sops set secrets/secrets.yaml '["media_tls_pk12_pass"]' '"your-password"'
   ```

5. **Commit, push, deploy**. The module's activation script extracts PEM cert+key to `/var/lib/caddy/tls/` during boot, before Caddy starts.

***

### Adding a New Host to Secrets

Each host that declares secrets needs its SSH host key added to `.sops.yaml` to decrypt them at boot time.

**1. Get the host's SSH host key (ed25519):**

Run on the new host:
```bash
sudo cat /etc/ssh/ssh_host_ed25519_key.pub | ssh-to-age
```

Or from your local machine:
```bash
ssh new-hostname "sudo cat /etc/ssh/ssh_host_ed25519_key.pub | ssh-to-age"
```

This outputs something like: `age1abc123...`

**2. Add the key to `.sops.yaml`:**

```yaml
keys:
  - &admin ssh-ed25519 AAAAC3...   # Personal editing key (existing form)
  - &t29769 age1...                # Existing host key
  - &p27691 age1...                # Existing host key
  - &p22725 age1...                # Existing host key
  - &newhost age1abc123            # NEW HOST - add this line

creation_rules:
  - path_regex: secrets/[^/]+\.yaml$
    key_groups:
      - age:
          - *admin
          - *t29769
          - *p27691
          - *p22725
          - *newhost   # Add this reference
```

**Note:** The `sops.defaultSopsFile` is configured automatically in `flake.nix` for all hosts. You only need to add `sops.age.sshKeyPaths` and any `sops.secrets` definitions in your host config. Before re-encrypting, verify every host that declares secrets has a recipient in `.sops.yaml`; `P32338` currently declares secrets but has no recipient.

**3. Configure the host to use sops:**

In `hosts/new-hostname/default.nix`, add:
```nix
sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
```

**4. Re-encrypt secrets with all keys:**

After adding a new host key to `.sops.yaml`, re-encrypt the secrets so the new host can decrypt them:

```bash
nix develop

# Re-encrypt for all keys in .sops.yaml
sops updatekeys secrets/secrets.yaml
```

After re-encrypting, return to [Adding a New Host](#adding-a-new-host) and complete step 8. Stage `.sops.yaml` and `secrets/secrets.yaml` with the host files when they changed; avoid `git add -A` so unrelated files are not included.

***

## One-Time Setup

### SSH Keys

SSH password authentication is disabled by default (`PasswordAuthentication = false`). Ensure your
public key is listed in `modules/common.nix` under `users.users.admin.openssh.authorizedKeys.keys`
before deploying to a new host.

No `initialPassword` is configured; key-based access is required. Hosts built from older
configurations may still have a locally set password in `/etc/shadow`; rotate or clear it on
the host if it may still be a placeholder.

### Media Directories

Create media directories manually on each host:

```bash
sudo mkdir -p /srv/media/{music,video,audiobooks}
sudo chown -R admin:media /srv/media
sudo chmod -R 775 /srv/media

sudo chmod 755 /srv/media/{music,video,audiobooks}
```

## Samba File Sharing (Optional Module)
If `services.mediaServer.samba.enable = true` is set, the module automatically:

- Enables the Samba server
- Opens firewall ports
- Creates a share mapped to your media root directory

### Adding a Samba User
Samba users must exist as Linux users and also have a Samba password entry.

**Make sure the Admin user exists before adding a new SAMBA user**

**Add the user to Samba:**

```shell
sudo smbpasswd -a admin
sudo smbpasswd -e admin
```

The user can now authenticate when connecting to the share from Windows, macOS, or Linux.

### Connecting to the Share

In all cases, credentials are:
- **Username:** `admin`
- **Password:** the Samba password set with `smbpasswd` above (NOT the Linux login password)
- **Domain:** leave blank, or the server's hostname

#### From Windows

The reliable way is **PowerShell**, not File Explorer's "Map Network Drive" dialog. File Explorer's mapper defaults to your current Windows login credentials (which Samba doesn't know about) and fails with a misleading "A device attached to your system is not functioning" error.

Open PowerShell and run:

```powershell
net use M: \\<hostname>\media /user:admin /persistent:yes
```

For example: `net use M: \\P27691\media /user:admin /persistent:yes`

You'll be prompted for the Samba password once. The share appears as drive `M:` in File Explorer and auto-reconnects on every login.

To disconnect later: `net use M: /delete`

If you prefer the "Map Network Drive" GUI, you **must** check "Connect using different credentials" in the dialog — otherwise it silently tries your Windows login and fails.

#### From macOS

Finder → ⌘K → enter `smb://<hostname>/media`. Authenticate when prompted.

#### From Linux

```bash
# Browse with smbclient:
smbclient //<hostname>/media -U admin

# Or mount persistently (requires cifs-utils):
sudo mount -t cifs //<hostname>/media /mnt/media \
  -o username=admin,uid=$(id -u),gid=$(id -g)
```


### PR checks and reboot gate

`.github/workflows/pr-checks.yml` runs on PRs targeting `main` or `dev`:

- `tests`: `nix flake check`, Node package tests, and `tests/*.sh`.
- `deploy-impact`: runs `scripts/change-impact.sh <base> <head>`, which evals every host at the head revision and the PR's merge base (no builds) and posts a PR comment listing, per host, whether kernel/initrd/kernel-modules/NVIDIA userspace changed (**reboot required**), which systemd units will restart, and whether `.sops.yaml`/`secrets/` changed. If any host needs a reboot the check **fails** until the PR carries the `approved-for-downtime` label; add it only when a maintenance window is agreed. Service restarts and secrets changes are warnings only.

To make this a hard gate, require both checks in the `main` branch-protection rules. Run the report locally with `scripts/change-impact.sh origin/main HEAD` (exit 2 = reboot-class change).


## Testing

```bash
./tests/run-all.sh   # flake check + Node tests + every tests/*.sh harness
```

Every change ships with the test that would catch its failure mode; see "Testing requirements" in [AGENTS.md](AGENTS.md) for what to add for each kind of change. Tests never hardcode hostnames; they discover hosts from the flake.

## GitOps Deployment with Comin

**Comin** is a pull-based deployment tool for NixOS. Each host runs a small agent that **polls the configured Git remote** and **automatically applies** the NixOS configuration associated with that machine (via flake outputs). It supports **testing branches per host** and **safe deployments** you can roll back easily.

### Why use Comin here?

*   **Hands-off deploys:** Push to Git; hosts pull and apply.
*   **Reproducible:** Flakes pin inputs; every change is versioned.
*   **Testing branches per host:** Trial changes on a sandbox, then promote.
*   **Rollbacks:** NixOS generations remain available; roll back at boot or with `--rollback`. Comin generations (`system-profiles/comin-*`) are kept for 10 days by the daily Nix GC; a stale default `system` profile (see "Nix garbage collection" in `AGENTS.md`) is not a supported rollback target and is pruned automatically.

***

### 1) Enable Comin on your host

- Comin polls GitHub for a host's configuration (based on hostname) and automatically detects changes on the **`main`** branch (or `dev` for T29769).
- Comin will **switch** to the matching branch build and activate it.

### 2) Testing workflow

Comin also supports **`testing-<hostname>`** branches; a matching host runs `nixos-rebuild test`
(**`switch-to-configuration test`**), which activates the config without changing the bootloader.

The normal workflow here is:

1.  Branch from `dev`, make the change, and commit:
    ```bash
    git switch -c <initials>/<descriptive-slug> dev
    # edit, commit
    ```

2.  After approval, merge into `dev` and push. Comin deploys `dev` to `T29769` only:
    ```bash
    git switch dev
    git merge --ff-only <initials>/<descriptive-slug>
    git push origin dev
    ```

3.  Verify on the sandbox:
    ```bash
    sudo journalctl -u comin -n 200 --no-pager
    sudo systemctl status podman-emby caddy
    ```

4.  Promote to production by opening a `dev` → `main` GitHub pull request. Agents must never
    push directly to `main`.

***

## Alerting (Grafana-managed)

Alert rules are provisioned declaratively in `modules/monitoring.nix` under
`services.grafana.provision.alerting.rules.settings`. Grafana handles rule evaluation and
notification routing; Alertmanager is also enabled on loopback but has only an empty default
receiver. Contact points and notification policies are configured in the Grafana UI.

### Components

- **Prometheus** (`127.0.0.1:9001`) — scrapes local exporters and jobs.
- **Grafana** (`127.0.0.1:3000`) — dashboards and alert rules; Caddy proxies external access.
- **Alertmanager** (`127.0.0.1:9093`) — loopback only; not the main alerting path here.
- **Exporters** — node (`9100`), smartctl (`9101`), blackbox (`9115`), Comin (`4243`); Prometheus also has a Caddy scrape target (`2019`), but Caddy HTTP metrics are not enabled by the current config.
- **Emby exporter** (`8097`) — enabled when both `emby.enable = true` and `emby.apiKeyFile` are set.

### Alert Rules

| Alert | Description | Severity | When |
|-------|-------------|----------|------|
| High CPU | CPU > 90% for 5m | warning | always |
| High Memory | Memory > 90% for 5m | warning | always |
| Disk Space Critical | Root filesystem > 90% for 5m | none | always |
| Jellyfin Down | Metrics target unavailable for 2m | critical | Jellyfin enabled |
| Emby Down | Blackbox probe fails for 2m | critical | Emby enabled |
| Emby Exporter Down | Metrics target unavailable for 2m | warning | Emby enabled |
| Comin Down | Metrics target unavailable for 2m | critical | always |
| Audiobookshelf Down | Blackbox probe fails for 2m | critical | always (probe) |
| Dispatcharr Down | Blackbox probe fails for 2m | critical | Dispatcharr enabled |
| NVIDIA Driver Mismatch | `nvidia-smi` fails or check is stale > 15m | critical | NVIDIA GPU enabled |

Every rule sets `noDataState` and `execErrState`; the NVIDIA rule treats missing data as
alerting because a stale health metric is unsafe.

### Dead-man switch (optional)

Enable `services.monitoring.enableDeadManSwitch = true` and set
`services.monitoring.deadManURLFile` to a sops-decrypted file containing the heartbeat URL.
The `deadman-ping.service` / `deadman-ping.timer` pair is created only when **both** are set,
and pings every 30 seconds at `:30`. A toggle without a URL file intentionally creates no unit.

### Configuration

1. **Datasources** — Prometheus is provisioned automatically with UID `PBFA97CFB590B2093`.
2. **Contact Points** — Configure in Grafana UI: **Alerting → Contact points**.
3. **Notification Policies** — Configure in Grafana UI: **Alerting → Notification policies**.

### Adding Custom Alerts

To add new alerts, edit `modules/monitoring.nix` following this format:

```nix
alerting.rules.settings = {
  apiVersion = 1;
  groups = [{
    name = "your_group";
    folder = "monitoring";
    interval = "30s";
    rules = [{
      uid = "your-uid";
      title = "Your Alert";
      condition = "A";
      data = [{
        refId = "A";
        relativeTimeRange = { from = 300; to = 0; };
        datasourceUid = "PBFA97CFB590B2093";
        model = {
          datasource = { type = "prometheus"; uid = "PBFA97CFB590B2093"; };
          expr = "your_promql_query > threshold";
          intervalMs = 1000;
          maxDataPoints = 43200;
          refId = "A";
        };
      }];
      noDataState = "NoData";
      execErrState = "Alerting";
      for = "5m";
      annotations = {
        summary = "Alert summary";
        description = "Alert description";
      };
      labels = { severity = "warning"; };
    }];
  }];
};
```

### Useful Commands

```bash
# View Prometheus metrics
curl http://localhost:9001/metrics

# View Grafana logs
sudo journalctl -u grafana -n 50
```
