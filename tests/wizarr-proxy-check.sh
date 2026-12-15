#!/usr/bin/env bash
# Wizarr must stay reachable only through Caddy. The image binds 0.0.0.0:5690
# (WIZARR_HOST is ignored), so the firewall must keep 5690 closed. Trusting
# X-Forwarded-For while 5690 is reachable from the LAN would let clients spoof
# their IP and bypass rate limits.
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
f="$repo/modules/media-server.nix"
grep -q 'WIZARR_HOST = "127.0.0.1";' "$f" || { echo "FAIL: WIZARR_HOST is not 127.0.0.1" >&2; exit 1; }
grep -q 'TRUST_PROXY_HEADERS = "true";' "$f" || { echo "FAIL: TRUST_PROXY_HEADERS is not set" >&2; exit 1; }
if grep -q 'wizarr.enable \] \[ 5690 \]\|wizarr.enable \[ 5690 \]' "$f"; then
  echo "FAIL: port 5690 is still opened in the firewall" >&2; exit 1
fi
echo "ok: TRUST_PROXY_HEADERS on, port 5690 closed in firewall (reachable only via Caddy)"
