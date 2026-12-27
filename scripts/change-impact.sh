#!/usr/bin/env bash
#
# Report what a change will do to each host when it deploys, by comparing the
# evaluated configs at two git revisions (eval only, nothing is built).
#
#   scripts/change-impact.sh <base-rev> <head-rev>   (default: origin/main HEAD)
#
# The comparison is against what the merge would deploy: a simulated merge of
# base and head (git merge-tree --write-tree), compared to the base tip. This
# avoids reporting base-branch changes as new restarts/reboots when the same
# content lands on head as a cherry-pick (issue #141), while keeping the
# merge-base protection from d470130 for base-only commits.
#
# If the merge has conflicts, or the simulated commit cannot be created, the
# script falls back to comparing the merge base against head and says so in
# the report.
#
# Side effect: merge-tree and commit-tree write unreferenced objects into the
# repo's object store (git gc removes them). The simulated commit uses fixed
# author and committer identity, so it does not depend on the caller's git
# config.
#
# Writes a Markdown report to stdout. Exit codes:
#   0  no reboot-class change
#   2  at least one host needs a reboot (kernel, initrd, kernel modules, NVIDIA)
# Service restarts and secrets changes are warnings only and never change the
# exit code.
set -euo pipefail

# CHANGE_IMPACT_REPO is a test seam for tests/change-impact-check.sh.
repo="${CHANGE_IMPACT_REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
base="$(git -C "$repo" rev-parse "${1:-origin/main}")"
head="$(git -C "$repo" rev-parse "${2:-HEAD}")"
compare_base="$(git -C "$repo" merge-base "$base" "$head")"

# Defaults: the merge-base comparison. Replaced below only if the simulated
# merge succeeds.
compare_rev="$compare_base"
head_rev="$head"
report_from="$compare_base"
report_to="$head"
merge_mode="fallback"   # simulated | conflict | error

if merge_tree_out="$(git -C "$repo" merge-tree --write-tree "$base" "$head" 2>/dev/null)"; then
  merge_tree="$(printf '%s\n' "$merge_tree_out" | head -n1)"
  if [ -n "$merge_tree" ] && simulated="$(
       GIT_AUTHOR_NAME=deploy-impact GIT_AUTHOR_EMAIL=deploy-impact@localhost \
       GIT_COMMITTER_NAME=deploy-impact GIT_COMMITTER_EMAIL=deploy-impact@localhost \
       git -C "$repo" commit-tree "$merge_tree" -p "$base" -p "$head" -m "simulated merge"
     )"; then
    compare_rev="$base"
    head_rev="$simulated"
    report_from="$base"
    report_to="$simulated"
    merge_mode="simulated"
  else
    merge_mode="error"
  fi
else
  merge_mode="conflict"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

flake() { printf 'git+file://%s?rev=%s' "$repo" "$1"; }

hosts="$(nix eval --raw "$(flake "$head")#nixosConfigurations" --apply 'x: builtins.concatStringsSep " " (builtins.attrNames x)' 2>/dev/null)"

# One "key<TAB>store path" line per boot-critical component or systemd unit.
snapshot() {
  local rev="$1" host="$2"
  nix eval --raw "$(flake "$rev")#nixosConfigurations.$host.config" --apply '
    c:
    let
      try = e: let r = builtins.tryEval e; in if r.success then r.value else "none";
      boot = {
        "kernel" = try c.boot.kernelPackages.kernel.outPath;
        "initrd" = try c.system.build.initialRamdisk.outPath;
        "kernel-modules" = try c.system.modulesTree.outPath;
        "nvidia-userspace" = if (c.services.mediaServer.gpu or "none") == "nvidia" then try c.hardware.nvidia.package.outPath else "n/a";
      };
      units = builtins.mapAttrs (_: u: try u.unit.outPath) c.systemd.units;
      line = p: k: v: "${p}\t${k}\t${v}\n";
    in
      builtins.concatStringsSep ""
        ((builtins.attrValues (builtins.mapAttrs (line "boot") boot))
         ++ (builtins.attrValues (builtins.mapAttrs (line "unit") units)))
  ' | sort
}

reboot_hosts=0
{
  echo "## Deploy impact: \`${report_from:0:7}\` -> \`${report_to:0:7}\`"
  echo
  case "$merge_mode" in
    simulated)
      echo "> Comparing base tip \`${base:0:7}\` with a simulated merge of base and head, so base-branch changes that already reached head as cherry-picks are not reported."
      echo
      ;;
    conflict)
      echo "> The merge of base and head has conflicts, so this report falls back to merge base \`${compare_base:0:7}\` -> head. Base-branch-only commits may be reported as changes; check them by hand."
      echo
      ;;
    error)
      echo "> The simulated merge commit could not be created, so this report falls back to merge base \`${compare_base:0:7}\` -> head. Base-branch-only commits may be reported as changes; check them by hand."
      echo
      ;;
  esac
  for host in $hosts; do
    if ! snapshot "$compare_rev" "$host" > "$tmp/$host.base" 2>/dev/null; then
      echo "### $host: not evaluable at base (new host?), skipped"
      echo
      continue
    fi
    snapshot "$head_rev" "$host" > "$tmp/$host.head"

    boot_changed="$(join -t $'\t' -j1 \
      <(awk -F'\t' '$1=="boot"{print $2"\t"$3}' "$tmp/$host.base") \
      <(awk -F'\t' '$1=="boot"{print $2"\t"$3}' "$tmp/$host.head") \
      | awk -F'\t' '$2!=$3{print $1}')"

    # Units whose file changed, were added, or were removed.
    unit_changed="$({ diff <(awk -F'\t' '$1=="unit"{print $2"\t"$3}' "$tmp/$host.base") \
                         <(awk -F'\t' '$1=="unit"{print $2"\t"$3}' "$tmp/$host.head") \
      | awk -F'\t' '/^[<>]/{sub(/^[<>] /,""); print $1}' | sort -u; } || true)"

    if [ -n "$boot_changed" ]; then
      reboot_hosts=$((reboot_hosts + 1))
      echo "### $host: REBOOT REQUIRED"
      echo
      echo "Changed boot-critical components: $(echo "$boot_changed" | paste -sd, - | sed 's/,/, /g')."
      echo "nixos-auto-reboot will schedule a reboot in the 03:00-05:00 window."
      echo
    elif [ -z "$unit_changed" ]; then
      echo "### $host: no change"
      echo
      continue
    else
      echo "### $host: no reboot"
      echo
    fi
    if [ -n "$unit_changed" ]; then
      echo "<details><summary>$(echo "$unit_changed" | wc -l) systemd unit(s) change (restart on switch)</summary>"
      echo
      echo "$unit_changed" | sed 's/^/- `/; s/$/`/'
      echo
      echo "</details>"
      echo
    fi
  done

  secrets="$(git -C "$repo" diff --name-only "$compare_rev" "$head_rev" -- .sops.yaml secrets/)"
  if [ -n "$secrets" ]; then
    echo "### Warning: secrets/host-key files changed"
    echo
    echo "$secrets" | sed 's/^/- `/; s/$/`/'
    echo
    echo "Confirm every affected host can still decrypt (\`sops updatekeys\` run, host keys present)."
    echo
  fi

  if [ "$reboot_hosts" -gt 0 ]; then
    echo "**$reboot_hosts host(s) will reboot. Hold this merge until a maintenance window, then add the \`approved-for-downtime\` label.**"
  else
    echo "No reboot-class changes."
  fi
}

[ "$reboot_hosts" -gt 0 ] && exit 2
exit 0
