#!/bin/sh
# Install/refresh the AirSIM click for the current user (no rootfs writes:
# /opt/click.ubuntu.com is bind-mounted from the userdata partition).
set -eu

DIST=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/dist
CLICK=$(ls "$DIST"/com.tooktang.airsim_*.click | sort | tail -1)
[ -n "${CLICK:-}" ] || { echo "no .click in $DIST — run ut/build.sh first" >&2; exit 1; }

echo "installing $CLICK"
pkcon install-local --allow-untrusted "$CLICK"

echo
echo "installed clicks:"
click list | grep airsim || true
echo
APPID="$(click info "$CLICK" | python3 -c 'import json,sys; m=json.load(sys.stdin); print(m["name"]+"_"+list(m["hooks"])[0]+"_"+m["version"])')"
echo "app id: $APPID"
echo "launch on-device: ubuntu-app-launch $APPID   (or tap the icon in the app grid)"
echo
echo "To keep a call alive in the background, add this app id to UT Tweak Tool"
echo "→ Apps → Prevent app suspension."
