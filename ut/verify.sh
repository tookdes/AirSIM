#!/bin/sh
# End-to-end verification for the AirSIM Ubuntu Touch build.
# Usage: SCRATCH=/path/to/out ut/verify.sh [--skip-install]
set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SCRATCH="${SCRATCH:-/tmp/airsim-verify}"
mkdir -p "$SCRATCH"

echo "== 1. env audit =="
{
    . "$HOME/Env/env.sh"
    echo "PATH=$PATH"
    printf 'rustc   : %s\n' "$(command -v rustc)"; rustc --version
    printf 'cargo   : %s\n' "$(command -v cargo)"; cargo --version
    printf 'gcc     : %s -> %s\n' "$HOME/Env/bin/gcc" "$(readlink -f "$HOME/Env/bin/gcc")"
} > "$SCRATCH/env-audit.log" 2>&1
echo "   wrote env-audit.log"

echo "== 2. clean rebuild =="
( cd "$REPO_ROOT" && ut/build.sh ) > "$SCRATCH/build.log" 2>&1 || {
    echo "   BUILD FAILED:"; tail -40 "$SCRATCH/build.log"; exit 1; }
VERSION=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$REPO_ROOT/ut/manifest.json")
CLICK="$REPO_ROOT/ut/dist/com.tooktang.airsim_${VERSION}_armhf.click"
[ -s "$CLICK" ] || { echo 'missing expected click' >&2; exit 1; }
{
    click info "$CLICK"
    python3 - "$CLICK" <<'EOF'
import json, subprocess, sys
info = json.loads(subprocess.check_output(["click", "info", sys.argv[1]]).decode())
assert info["architecture"] == "armhf", info["architecture"]
assert info["framework"].startswith("ubuntu-sdk-16.04"), info["framework"]
assert set(info["hooks"]["AirSIM"].keys()) == {"apparmor", "desktop"}, info["hooks"]
print("BUILD GATE OK:", info["name"], info["version"], info["framework"], info["architecture"])
EOF
} >> "$SCRATCH/build.log" 2>&1
grep "BUILD GATE OK" "$SCRATCH/build.log"

if [ "${1:-}" != "--skip-install" ]; then
    echo "== 3. user-scope install =="
    {
        pkcon install-local --allow-untrusted "$CLICK"
        echo "--- click list ---"
        click list
        echo "--- app id ---"
        click info "$CLICK" | python3 -c 'import json,sys;m=json.load(sys.stdin);print("APPID="+m["name"]+"_"+list(m["hooks"])[0]+"_"+m["version"])'
    } > "$SCRATCH/install.log" 2>&1 || { echo "INSTALL FAILED:"; tail -20 "$SCRATCH/install.log"; exit 1; }
    grep -q "^APPID=com.tooktang.airsim_AirSIM" "$SCRATCH/install.log"
    grep "^APPID=" "$SCRATCH/install.log"
fi

echo "== 4. offscreen launches x2 =="
BIN="$REPO_ROOT/target/release/airsim-ut"
DATA="$SCRATCH/airsim-data"
AIRSIM_API_TOKEN="${AIRSIM_API_TOKEN:-$(python3 -c 'import os,binascii; print(binascii.hexlify(os.urandom(32)).decode())')}"
export AIRSIM_API_TOKEN
export AIRSIM_QML_DIR="$REPO_ROOT/crates/ut/qml"
export QT_QPA_PLATFORM=offscreen
export QT_QUICK_BACKEND=software
export AIRSIM_DUMP_TREE=1

run_smoke() {
    local log="$1"
    rm -rf "$DATA"
    mkdir -p "$DATA"
    "$BIN" --data-dir "$DATA" --mock-server --smoke-test 8 > "$log" 2>&1 || {
        echo "SMOKE FAILED ($log):"; tail -40 "$log"; return 1
    }
    grep -q "\[ui\] ready" "$log" || { echo "missing [ui] ready in $log"; tail -40 "$log"; return 1; }
    grep -q "DUMP_COMPLETE" "$log" || { echo "missing DUMP_COMPLETE in $log"; tail -40 "$log"; return 1; }
}

run_smoke "$SCRATCH/launch-run1.log"
run_smoke "$SCRATCH/launch-run2.log"

echo "== 5. mock isolation (store persistence is tested by the Release crate tests) =="
[ ! -e "$DATA/store.json" ] || { echo 'mock wrote a persistent store' >&2; exit 1; }

echo "verify OK"
