#!/usr/bin/env bash
# Combined case: a main-only hotfix (on a separate unit) plus a same-content
# cherry-pick on dev. Neither may be reported as a systemd unit change.
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

R="$tmp/repo"
git init -q -b main "$R"
git -C "$R" config user.email test@example.com
git -C "$R" config user.name test

printf 'unit-a=1\n' > "$R/file"
printf 'hotfix=0\n' > "$R/hotfix-unit"
git -C "$R" add file hotfix-unit
git -C "$R" commit -qm C0

git -C "$R" checkout -q -b dev
printf 'docs\n' > "$R/docs.md"
git -C "$R" add docs.md
git -C "$R" commit -qm docs

git -C "$R" checkout -q main
printf 'unit-a=2\n' > "$R/file"
git -C "$R" commit -qam B
b_commit="$(git -C "$R" rev-parse main)"
printf 'hotfix=1\n' > "$R/hotfix-unit"
git -C "$R" commit -qam hotfix-main-only
main_tip="$(git -C "$R" rev-parse main)"

git -C "$R" checkout -q dev
git -C "$R" cherry-pick -n "$b_commit"
git -C "$R" commit -qm B-prime
dev_tip="$(git -C "$R" rev-parse dev)"

mkdir -p "$tmp/bin"
cat > "$tmp/bin/nix" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
args="$*"
case "$args" in
  *".config"*)
    rev="$(sed -n 's/.*?rev=\([^#]*\)#.*/\1/p' <<<"$args" | head -n1)"
    r="${TEST_REPO:?TEST_REPO is required}"
    file="$(git -C "$r" show "${rev}:file")"
    hot="$(git -C "$r" show "${rev}:hotfix-unit")"
    printf 'unit\tcaddy.service\t/nix/store/%s-unit\n' "$(printf '%s' "$file" | sha256sum | cut -c1-10)"
    printf 'unit\tjellyfin.service\t/nix/store/%s-unit\n' "$(printf '%s' "$hot" | sha256sum | cut -c1-10)"
    ;;
  *) printf 'HOST' ;;
esac
EOF
chmod +x "$tmp/bin/nix"

status=0
out="$(CHANGE_IMPACT_REPO="$tmp/repo" TEST_REPO="$tmp/repo" PATH="$tmp/bin:$PATH" \
  bash "$repo/scripts/change-impact.sh" "$main_tip" "$dev_tip")" || status=$?
echo "$out"

[ "$status" = 0 ] || { echo "FAIL: expected exit 0, got $status" >&2; exit 1; }
if grep -q 'systemd unit' <<<"$out"; then
  echo 'FAIL: hotfix plus cherry-pick reported a systemd unit change' >&2
  exit 1
fi
grep -q 'simulated merge of base and head' <<<"$out" \
  || { echo 'FAIL: report did not say the simulated merge was used' >&2; exit 1; }

echo 'hotfix plus cherry-pick not reported: ok'
