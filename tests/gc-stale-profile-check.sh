#!/usr/bin/env bash
#
# Exercise the nix-gc pre-step that drops a stale default `system` profile.
#
# Comin never advances /nix/var/nix/profiles/system, so its install-time
# generation would pin an old closure (old rsync, kernel, ...) forever. The
# real script (systemd.services.nix-gc.preStart in modules/common.nix) is
# extracted with `nix eval`; this harness points it at a throwaway profile tree
# and checks each branch: stale -> removed, in use / recent / unresolvable ->
# kept, and that no failure can abort GC.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'chmod -R u+w "$tmp" 2>/dev/null || true; rm -rf "$tmp"' EXIT

hosts="$(nix eval --raw "$repo#nixosConfigurations" --apply 'x: builtins.concatStringsSep " " (builtins.attrNames x)' 2>/dev/null)"

# Every host must carry the pre-step and keep the original retention window.
for h in $hosts; do
  pre="$(nix eval --raw "$repo#nixosConfigurations.$h.config.systemd.services.nix-gc.preStart")"
  grep -q 'prune_stale_system_profile' <<<"$pre" || {
    echo "FAIL: $h nix-gc has no stale system profile pre-step" >&2; exit 1; }
  opts="$(nix eval --raw "$repo#nixosConfigurations.$h.config.nix.gc.options")"
  [ "$opts" = '--delete-older-than 10d' ] || {
    echo "FAIL: $h nix.gc.options changed unexpectedly: $opts" >&2; exit 1; }
done

host="${hosts%% *}"   # the script comes from modules/common.nix, so any host works
real_script="$(nix eval --raw "$repo#nixosConfigurations.$host.config.systemd.services.nix-gc.preStart")"

script="$tmp/script.sh"
perl -pe '
  s#/nix/var/nix/profiles#'"$tmp"'/profiles#g;
  s#/run/current-system#'"$tmp"'/run/current-system#g;
  s#/run/booted-system#'"$tmp"'/run/booted-system#g;
  s#/nix/store/[^/]+-(?:coreutils|findutils)[^/]*/bin/(\w+)#$1#g;
' <<<"$real_script" > "$script"

# Any other store path would not exist on a clean CI runner; fail loudly.
if grep -q '/nix/store/' "$script"; then
  echo 'FAIL: unstubbed /nix/store path left in script:' >&2
  grep -n '/nix/store/' "$script" >&2
  exit 1
fi

profiles="$tmp/profiles"
run="$tmp/run"

# Build a fresh tree: three fake system closures, Comin's profile, and a
# `system` profile whose generation(s) and age the case controls.
reset_tree() {
  chmod -R u+w "$tmp" 2>/dev/null || true
  rm -rf "$profiles" "$run" "$tmp/store"
  mkdir -p "$profiles/system-profiles" "$run" "$tmp/store"/{old,new,newer}
  ln -s "$tmp/store/new" "$profiles/system-profiles/comin-42-link"
  ln -s "$tmp/store/newer" "$profiles/system-profiles/comin-43-link"
  ln -s comin-43-link "$profiles/system-profiles/comin"
  ln -s "$tmp/store/newer" "$run/current-system"
  ln -s "$tmp/store/new" "$run/booted-system"
}

# add_gen <n> <closure> <age-days>
add_gen() {
  ln -s "$tmp/store/$2" "$profiles/system-$1-link"
  touch -h -d "$3 days ago" "$profiles/system-$1-link"
}

set_current() { ln -sfn "system-$1-link" "$profiles/system"; }

run_script() { bash -e "$script" 2>&1; }

pass() { printf '%-52s ok (%s)\n' "$1" "$2"; }
fail() { echo "FAIL: $1" >&2; echo "--- output ---" >&2; echo "$out" >&2; exit 1; }

comin_intact() {
  [ -L "$profiles/system-profiles/comin-42-link" ] &&
  [ -L "$profiles/system-profiles/comin-43-link" ] &&
  [ -L "$profiles/system-profiles/comin" ] || fail "$1: comin profile was touched"
  [ -d "$tmp/store/old" ] && [ -d "$tmp/store/new" ] && [ -d "$tmp/store/newer" ] ||
    fail "$1: store contents were touched"
}

assert_removed() {
  out="$(run_script)" || fail "$1: script failed"
  { [ ! -e "$profiles/system" ] && [ ! -L "$profiles/system" ]; } || fail "$1: system symlink still present"
  ! compgen -G "$profiles/system-*-link" >/dev/null || fail "$1: system-N-link still present"
  grep -q 'removing stale system profile' <<<"$out" || fail "$1: no removal message"
  comin_intact "$1"
  pass "$1" removed
}

assert_kept() {
  local name="$1" msg="$2"
  out="$(run_script)" || fail "$name: script failed"
  [ -L "$profiles/system" ] || fail "$name: system symlink was removed"
  compgen -G "$profiles/system-*-link" >/dev/null || fail "$name: system-N-link was removed"
  grep -q "$msg" <<<"$out" || fail "$name: expected message '$msg'"
  comin_intact "$name"
  pass "$name" kept
}

# 1. Stale: single old generation, neither running nor booted -> removed.
reset_tree; add_gen 6 old 40; set_current 6
assert_removed 'stale generation, not running or booted'

# 2. Stale with several old generations -> all removed (GC would otherwise
#    keep the newest one older than the cutoff).
reset_tree; add_gen 5 old 80; add_gen 6 old 40; set_current 6
assert_removed 'several stale generations'

# 3. Profile points at the running system (nixos-rebuild switch) -> kept.
reset_tree; add_gen 6 newer 40; set_current 6
assert_kept 'current generation is the running system' 'in use'

# 4. Profile points at the booted system -> kept.
reset_tree; add_gen 6 new 40; set_current 6
assert_kept 'current generation is the booted system' 'in use'

# 5. Old current generation but a recent generation exists (e.g. a rollback
#    pointed `system` at an older one) -> kept.
reset_tree; add_gen 6 old 40; add_gen 7 newer 3; set_current 6
assert_kept 'recent generation exists (rollback case)' 'newer than 10d'

# 6. A generation at the retention boundary: 9 days old counts as recent.
reset_tree; add_gen 6 old 9; set_current 6
assert_kept 'generation 9 days old is still recent' 'newer than 10d'

# 7. No system profile at all -> nothing to do, no error.
reset_tree
out="$(run_script)" || fail 'no profile: script failed'
grep -q 'no system profile' <<<"$out" || fail 'no profile: expected message'
comin_intact 'no profile'; pass 'no system profile' noop

# 8. Running system cannot be resolved -> refuse to prune.
reset_tree; add_gen 6 old 40; set_current 6; rm -f "$run/booted-system"
assert_kept 'booted-system missing' 'cannot resolve running system'
reset_tree; add_gen 6 old 40; set_current 6; rm -f "$run/current-system"
assert_kept 'current-system missing' 'cannot resolve running system'
reset_tree; add_gen 6 old 40; set_current 6
ln -sfn "$tmp/store/gone" "$run/current-system"   # dangling
assert_kept 'current-system dangling' 'cannot resolve running system'

# 9. Dangling `system` symlink (generation link already gone): never fatal.
reset_tree; ln -s system-9-link "$profiles/system"
out="$(run_script)" || fail 'dangling profile: script failed'
comin_intact 'dangling profile'; pass 'dangling system symlink' 'non-fatal'

# 10. Deletion failure must not abort GC (script exits 0, reports it).
#     Skipped as root, where directory permissions do not block deletes.
if [ "$(id -u)" -ne 0 ]; then
  reset_tree; add_gen 6 old 40; set_current 6
  chmod a-w "$profiles"
  out="$(run_script)" || fail 'unwritable profiles dir: script exited non-zero (would block GC)'
  chmod u+w "$profiles"
  grep -q 'pruning failed, continuing with GC' <<<"$out" || fail 'unwritable profiles dir: expected failure message'
  pass 'deletion failure does not block GC' non-fatal
else
  echo 'skipping unwritable-dir case (running as root)'
fi

echo 'all gc-stale-profile-check cases passed'
