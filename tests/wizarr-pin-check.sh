#!/usr/bin/env bash
# Wizarr must be pinned to an explicit release tag, never :latest, so that
# Renovate can propose upgrades and a restart cannot silently keep an old image.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
f="$repo/modules/media-server.nix"
if grep -q 'wizarr:latest' "$f"; then
  echo "FAIL: Wizarr image still uses :latest in modules/media-server.nix" >&2
  exit 1
fi
if ! grep -Eq 'image = "ghcr\.io/wizarrrr/wizarr:v[0-9]+\.[0-9]+\.[0-9]+";' "$f"; then
  echo "FAIL: Wizarr image is not pinned to a vX.Y.Z tag" >&2
  exit 1
fi
echo "ok: Wizarr image pinned to a release tag"
