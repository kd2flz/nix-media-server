
{ config, lib, options, pkgs, ... }:
let
  # Age-based GC retention; also the freshness window the stale-profile guard uses.
  gcRetentionDays = 10;
in
{

  # Enable SSH
  services.openssh = {
    enable = true;
    settings = {
      MaxAuthTries = 15;
      PasswordAuthentication = false;
      PermitRootLogin = "no";
    };
  };

  # Automatic Cleanup (Comin handles upgrades — only clean up old generations here)
  nix.gc.automatic = true;
  nix.gc.dates = "daily";
  nix.gc.options = "--delete-older-than ${toString gcRetentionDays}d";
  nix.settings.auto-optimise-store = true;

  # Comin deploys into /nix/var/nix/profiles/system-profiles/comin-N and never
  # advances the default `system` profile, so whatever generation that profile
  # held at install time stays its "current" generation. `nix-collect-garbage
  # --delete-older-than` never deletes a profile's current generation (and
  # always keeps the newest generation older than the cutoff), so the stale
  # closure — old rsync, kernel, drivers — would be pinned forever and show up
  # in store-inventory vulnerability scans. Drop the profile before GC when it
  # is provably not in use. Failure here must never block GC itself.
  #
  # Removed only when ALL hold:
  #   - /run/current-system and /run/booted-system both resolve,
  #   - the profile's current generation is neither of them,
  #   - no generation link is newer than the GC retention window (so a recent
  #     `nixos-rebuild switch` or `--rollback` is left alone).
  # Comin's system-profiles/comin-* generations are never touched.
  systemd.services.nix-gc.preStart = ''
    prune_stale_system_profile() {
      profiles=/nix/var/nix/profiles
      sys="$profiles/system"

      if [ ! -L "$sys" ]; then
        echo "nix-gc: no system profile, nothing to prune"
        return 0
      fi

      current="$(${pkgs.coreutils}/bin/readlink -f /run/current-system 2>/dev/null || true)"
      booted="$(${pkgs.coreutils}/bin/readlink -f /run/booted-system 2>/dev/null || true)"
      if [ ! -e "$current" ] || [ ! -e "$booted" ]; then
        echo "nix-gc: cannot resolve running system, keeping system profile"
        return 0
      fi

      live="$(${pkgs.coreutils}/bin/readlink -f "$sys" 2>/dev/null || true)"
      if [ -z "$live" ] || [ "$live" = "$current" ] || [ "$live" = "$booted" ]; then
        echo "nix-gc: system profile is in use, keeping it"
        return 0
      fi

      recent="$(${pkgs.findutils}/bin/find "$profiles" -maxdepth 1 -name 'system-*-link' -mtime -${toString gcRetentionDays} -print)"
      if [ -n "$recent" ]; then
        echo "nix-gc: system profile has generations newer than ${toString gcRetentionDays}d, keeping it"
        return 0
      fi

      echo "nix-gc: removing stale system profile (current generation $live is not running or booted)"
      ${pkgs.findutils}/bin/find "$profiles" -maxdepth 1 -name 'system-*-link' -delete
      ${pkgs.coreutils}/bin/rm -f "$sys"
    }

    prune_stale_system_profile || echo "nix-gc: stale system profile pruning failed, continuing with GC"
  '';

  ########################################
  # Auto-reboot when NixOS requires it
  ########################################
  # Comin applies new generations but cannot reboot. This service checks daily
  # whether boot-critical packages (kernel, initrd, kernel-modules) have changed
  # and reboots during the maintenance window (3-5 AM) if needed.
  #
  # Safety features:
  # - Only compares boot-critical components (same as NixOS autoUpgrade module)
  # - Maintenance window prevents reboots during working hours
  # - Wall message warns logged-in users before reboot
  # - 1-minute grace period; users can cancel with `shutdown -c`
  # - Persistent timer catches missed runs (e.g., system was off)
  # - Randomized delay prevents thundering herd across multiple hosts

  systemd.services.nixos-auto-reboot = {
    description = "Reboot if NixOS generation requires it";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];

    serviceConfig = {
      Type = "oneshot";
      Restart = "no";
    };

    script = let
      coreutils = "${pkgs.coreutils}";
      systemd = "${config.systemd.package}";
    in ''
      # Compare boot-critical components against the active generation.
      # Comin activates generations via /run/current-system but does not
      # update /nix/var/nix/profiles/system, so comparing against that stale
      # profile would always report a reboot as pending.
      booted="$(readlink /run/booted-system/{initrd,kernel,kernel-modules} 2>/dev/null || true)"
      built="$(readlink /run/current-system/{initrd,kernel,kernel-modules} 2>/dev/null || true)"

      if [ "$booted" = "$built" ]; then
        echo "Boot-critical packages are up to date, no reboot needed."
        exit 0
      fi

      echo "Boot-critical packages have changed."

      # Check if we're within the maintenance window (3 AM - 5 AM)
      current_hour="$(${coreutils}/bin/date +%H)"
      if [ "$current_hour" -ge 3 ] && [ "$current_hour" -lt 5 ]; then
        # Warn logged-in users
        ${pkgs.util-linux}/bin/wall "NixOS upgrade requires reboot. System will reboot in 1 minute. Run 'sudo shutdown -c' to cancel."
        echo "Rebooting in 1 minute..."
        ${systemd}/bin/shutdown -r +1 "NixOS upgrade requires reboot"
      else
        echo "Outside maintenance window (3-5 AM). Will retry tomorrow."
      fi
    '';
  };

  systemd.timers.nixos-auto-reboot = {
    description = "Daily check for NixOS reboot requirement";
    wantedBy = [ "timers.target" ];

    timerConfig = {
      OnCalendar = "03:00";
      Persistent = true;
      RandomizedDelaySec = "15min";
    };
  };

  # Define admin user
  users.users.admin = {
    isNormalUser = true;
    extraGroups = [ "wheel" "video" "media" ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBvUDztxgvoUy+8Q4FoSflZ2ezd3dBhKqFOm8mGvBHW+"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIE0ARZVaze3Za4h3q12NKKB3f2fpIi4m4sEkh0wf5apy"
    ];
  };

  # LAN networking
  networking.networkmanager.enable = true;

  # Enable Podman
  virtualisation.containers.enable = true;
  virtualisation.podman.enable = true;

  services.avahi = {
    enable = true;
    nssmdns4 = true;
    openFirewall = true;
  };

  # Add System packages
  environment.systemPackages = with pkgs; [
    w3m
    fish
  ];

  # Configure the Gnome Desktop environment
  services.displayManager.gdm = {
    enable = true;
    autoSuspend = false;
  };
  services.desktopManager.gnome.enable = true;

  # Allow unfree packages
  nixpkgs.config.allowUnfree = true;

  # Set the System State Version - don't change this after first deploy
  system.stateVersion = "25.11";

}
