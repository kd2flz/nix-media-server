#!/usr/bin/env bash
# Regression test for the merge-conflict fallback: when base and head conflict,
# the report must say it fell back to the merge base, and exit 0 (no reboot).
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
printf 'unit-a=dev\n' > "$R/file"
git -C "$R" commit -qam dev-change
dev_tip="$(git -C "$R" rev-parse dev)"

git -C "$R" checkout -q main
printf 'unit-a=main\n' > "$R/file"
git -C "$R" commit -qam main-change
main_tip="$(git -C "$R" rev-parse main)"
merge_base="$(git -C "$R" merge-base main dev)"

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
grep -q 'has conflicts, so this report falls back to merge base' <<<"$out" \
  || { echo 'FAIL: conflict fallback note missing' >&2; exit 1; }
grep -q "\`${merge_base:0:7}\` -> \`${dev_tip:0:7}\`" <<<"$out" \
  || { echo 'FAIL: header does not show merge base -> head on the fallback path' >&2; exit 1; }

echo 'merge-conflict fallback reported: ok'
