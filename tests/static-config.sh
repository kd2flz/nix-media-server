#!/usr/bin/env bash
#
# For every host in the flake, assert that the monitoring wiring matches what
# that host's own config enables. No hostnames are hardcoded: adding
# hosts/<name>/ automatically adds it to this check.
#
#   Dispatcharr enabled        <=> dispatcharr probe + alert
#   live-sports EPG enabled    <=> live-sports-epg probe + alert (listenPort > 0)
#   gpu = "nvidia"             <=> nvidia-driver-check service/timer + alert
#   dead-man switch + URL set  <=> deadman-ping service/timer
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail=0

hosts="$(nix eval --raw "$repo#nixosConfigurations" \
  --apply 'x: builtins.concatStringsSep " " (builtins.attrNames x)' 2>/dev/null)"
[ -n "$hosts" ] || { echo 'FAIL: no hosts discovered' >&2; exit 1; }

for host in $hosts; do
  lines="$(nix eval --raw "$repo#nixosConfigurations.$host.config" --apply '
    c:
    let
      has = s: sub: builtins.match (".*" + sub + ".*") s != null;
      prefix = p: s: builtins.substring 0 (builtins.stringLength p) s == p;
      b = x: if x then "yes" else "no";
      ms = c.services.mediaServer;
      mon = c.services.monitoring;
      nvidia = ms.gpu == "nvidia";
      epg = ms.liveSportsEpg.enable && ms.liveSportsEpg.listenPort > 0;
      disp = ms.dispatcharr.enable;
      grab = ms.dispatcharr.epgGrabber.enable && ms.dispatcharr.epgGrabber.port > 0;
       sync = ms.dispatcharr.epgSync.enable;
       deadman = mon.enableDeadManSwitch && mon.deadManURLFile != null;
       embyExp = ms.emby.enable && ms.emby.apiKeyFile != null;
       jobs = builtins.toJSON (map (s: s.job_name) c.services.prometheus.scrapeConfigs);

       rules = builtins.toJSON c.services.grafana.provision.alerting.rules.settings;

      svc = c.systemd.services;
      tim = c.systemd.timers;
      containers = c.virtualisation.oci-containers.containers;
      ports = c.networking.firewall.allowedTCPPorts;
      grafanaSecurity = c.services.grafana.settings.security;
      row = name: want: got: "${name}\t${b want}\t${b got}\n";
    in
      row "dispatcharr probe"        disp    (has jobs "\"dispatcharr\"")
      + row "dispatcharr alert"      disp    (has rules "\"uid\":\"dispatcharr-down\"")
      + row "live-sports-epg probe"  epg     (has jobs "\"live-sports-epg\"")
      + row "live-sports-epg alert"  epg     (has rules "\"uid\":\"live-sports-epg-down\"")
      + row "epg grabber container"  grab    (containers ? "iptv-org-epg")
      + row "epg grabber probe"      grab    (has jobs "\"iptv-org-epg\"")
      + row "epg grabber alert"      grab    (has rules "\"uid\":\"iptv-org-epg-down\"")
       + row "epg sync service"       sync    (svc ? "dispatcharr-epg-sync")
       + row "epg sync timer"         sync    (tim ? "dispatcharr-epg-sync")
       + row "live-sports loopback"   epg     (svc ? "live-sports-epg" && svc."live-sports-epg".environment.LISTEN_HOST == "127.0.0.1")
       + row "jellyfin metrics fix"   ms.jellyfin.enable (has (svc.jellyfin.preStart or "") "<EnableMetrics>true</EnableMetrics>")
       + row "jellyfin analysis window" ms.jellyfin.enable ((svc.jellyfin.environment.JELLYFIN_FFmpeg__analyzeduration or "") == "3M" && (svc.jellyfin.environment.JELLYFIN_FFmpeg__probesize or "") == "100M")
       + row "emby exporter service"  embyExp (svc ? "emby-exporter")
       + row "nvidia check service"   nvidia  (svc ? "nvidia-driver-check")


      + row "nvidia check timer"     nvidia  (tim ? "nvidia-driver-check")
      + row "nvidia alert"           nvidia  (has rules "\"uid\":\"nvidia-driver-mismatch\"")
      + row "deadman-ping service"   deadman (svc ? "deadman-ping")
      + row "deadman-ping timer"     deadman (tim ? "deadman-ping")
      + row "speech probe removed"   false   (has jobs "\"speech-to-text\"")
      + row "speech alert removed"   false   (has rules "\"uid\":\"speech-to-text-down\"")
      + row "speech service removed" false   (svc ? "speech-to-text")
      + row "speech auth env removed" false  (svc ? "speech-to-text-auth-env")
      + row "ollama service removed" false   (svc ? "ollama")
      + row "open-webui removed"     false   (containers ? "open-webui")
      + row "mcp container removed"  false   (containers ? "dispatcharr-mcp")
      + row "mcp env removed"        false   (svc ? "dispatcharr-mcp-env")
      + row "mcp port closed"        false   (builtins.elem 8000 ports)
      + row "monitoring ports closed" false  (builtins.any (p: builtins.elem p [ 3000 9001 9093 ]) ports)
      + row "alertmanager loopback"  mon.enable (c.services.prometheus.alertmanager.listenAddress == "127.0.0.1")
      + row "grafana admin from file" mon.enable (prefix "$__file{" grafanaSecurity.admin_password)
      + row "grafana key from file"  mon.enable (prefix "$__file{" grafanaSecurity.secret_key)
  ' 2>/dev/null)"

  while IFS=$'\t' read -r name want got; do
    [ -n "$name" ] || continue
    printf '%-8s %-24s want=%-3s got=%-3s ' "$host" "$name" "$want" "$got"
    if [ "$want" = "$got" ]; then echo ok; else echo FAIL; fail=1; fi
  done <<<"$lines"
done

exit "$fail"
