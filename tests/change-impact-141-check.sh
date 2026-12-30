#!/usr/bin/env bash
# Regression test for #141: a base-branch change that also lands on head as a
# same-content cherry-pick after the merge base must not be reported as a
# systemd unit change. Expects a simulated merge (no fallback).
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

R="$tmp/repo"
git init -q -b main "$R"
git -C "$R" config user.email test@example.com
git -C "$R" config user.name test

printf 'unit-a=1\n' > "$R/file"
git -C "$R" add file
git -C "$R" commit -qm C0

git -C "$R" checkout -q -b dev
printf 'docs\n' > "$R/docs.md"
git -C "$R" add docs.md
git -C "$R" commit -qm docs

git -C "$R" checkout -q main
printf 'unit-a=2\n' > "$R/file"
git -C "$R" commit -qam B
main_tip="$(git -C "$R" rev-parse main)"

git -C "$R" checkout -q dev
git -C "$R" cherry-pick -n "$main_tip"
git -C "$R" commit -qm B-prime
dev_tip="$(git -C "$R" rev-parse dev)"

[ "$(git -C "$R" show "$main_tip:file")" = "$(git -C "$R" show "$dev_tip:file")" ] \
  || { echo 'FAIL: fixture: content should match' >&2; exit 1; }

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
    printf 'unit\tcaddy.service\t/nix/store/%s-unit\n' "$hash"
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
grep -q 'simulated merge of base and head' <<<"$out" \
  || { echo 'FAIL: report did not say the simulated merge was used' >&2; exit 1; }
if grep -q 'systemd unit' <<<"$out"; then
  echo 'FAIL: same-content cherry-pick was reported as a systemd unit change' >&2
  exit 1
fi
grep -q 'No reboot-class changes.' <<<"$out" \
  || { echo 'FAIL: expected "No reboot-class changes."' >&2; exit 1; }

echo 'same-content cherry-pick not reported as unit change: ok'
