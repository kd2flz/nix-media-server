#!/usr/bin/env bash
#
# Regression test for #141: when the base branch already contains a commit
# with the same effective content as a commit on the head branch (e.g. a
# cherry-pick), the PR should not be reported as changing systemd units.
#
# Shape:
#   main: C0 -> B  (file content changes)
#   dev:  C0 -> D (docs-only) -> B' (cherry-pick of B, same content as B)
# Compare base=main tip, head=dev tip. Expected: no systemd unit change.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

git init -q -b main "$tmp/repo"
git -C "$tmp/repo" config user.email test@example.com
git -C "$tmp/repo" config user.name test

printf 'base\n' > "$tmp/repo/file"
git -C "$tmp/repo" add file
git -C "$tmp/repo" commit -qm C0

# dev branches from C0
git -C "$tmp/repo" checkout -q -b dev
printf 'docs\n' > "$tmp/repo/docs.txt"
git -C "$tmp/repo" add docs.txt
git -C "$tmp/repo" commit -qm D

# B' on dev: same content change as B will have on main
printf 'changed\n' > "$tmp/repo/file"
git -C "$tmp/repo" add file
git -C "$tmp/repo" commit -qm "B-prime"
dev_tip="$(git -C "$tmp/repo" rev-parse dev)"

# B on main: same content as B'
git -C "$tmp/repo" checkout -q main
printf 'changed\n' > "$tmp/repo/file"
git -C "$tmp/repo" add file
git -C "$tmp/repo" commit -qm B
main_tip="$(git -C "$tmp/repo" rev-parse main)"

# Sanity: B and B' have identical file content but different commits.
[ "$main_tip" != "$dev_tip" ] || { echo 'FAIL: commits should differ' >&2; exit 1; }
same_main="$(git -C "$tmp/repo" show "${main_tip}:file")"
same_dev="$(git -C "$tmp/repo" show "${dev_tip}:file")"
[ "$same_main" = "$same_dev" ] || { echo 'FAIL: content should match' >&2; exit 1; }

# Stub nix. Returns a store path per unit derived from the content of "file"
# at the evaluated rev, so identical content => identical paths.
mkdir -p "$tmp/bin"
cat > "$tmp/bin/nix" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
args="$*"
case "$args" in
  *".config"*)
    rev="$(sed -n 's/.*?rev=\([^#]*\)#.*/\1/p' <<<"$args" | head -n1)"
    content="$(git -C "${TEST_REPO:?TEST_REPO is required}" show "${rev}:file")"
    hash="$(printf '%s' "$content" | sha256sum | cut -c1-10)"
    path="/nix/store/${hash}-unit"
    printf 'unit\tcaddy.service\t%s\n' "$path"
    printf 'unit\tjellyfin.service\t%s\n' "$path"
    ;;
  *) printf 'HOST' ;;
esac
EOF
chmod +x "$tmp/bin/nix"

out="$(CHANGE_IMPACT_REPO="$tmp/repo" TEST_REPO="$tmp/repo" PATH="$tmp/bin:$PATH" \
  bash "$repo/scripts/change-impact.sh" "$main_tip" "$dev_tip")" || status=$?
status=${status:-0}

echo "$out"

if grep -q 'systemd unit' <<<"$out"; then
  echo 'FAIL: cherry-picked/same-content change was reported as a systemd unit change' >&2
  exit 1
fi

echo 'same-content cherry-pick not reported as unit change: ok'
