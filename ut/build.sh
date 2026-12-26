#!/bin/sh
# Rebuild the AirSIM Ubuntu Touch click from a clean staged tree.
# Toolchain lives under $HOME/Env (userdata); nothing is installed into rootfs.
#
# Usage: ut/build.sh [--skip-tests]
set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
PKG_SRC="$REPO_ROOT/ut"
STAGE="$REPO_ROOT/ut/pkgroot"
DIST="$REPO_ROOT/ut/dist"

if [ -f "$HOME/Env/env.sh" ]; then
    # shellcheck disable=SC1090
    . "$HOME/Env/env.sh"
else
    echo "ERROR: $HOME/Env/env.sh missing — bootstrap the toolchain first (see docs/ubuntu-touch.md)" >&2
    exit 1
fi

export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-1}"
export CARGO_INCREMENTAL=0
export CARGO_TARGET_DIR="$REPO_ROOT/target"
export CARGO_PROFILE_DEV_DEBUG=0
export CARGO_PROFILE_TEST_DEBUG=0
export CARGO_PROFILE_RELEASE_LTO=off

echo "== cargo build (release) =="
cd "$REPO_ROOT"
if [ "${1:-}" != "--skip-tests" ]; then
    echo "== crate tests =="
    cargo test --release --locked -p airsim-crypto -p airsim-protocol -p airsim-audio -p airsim-client -p ut
fi
cargo build --release --locked -p ut

BIN="$REPO_ROOT/target/release/airsim-ut"
[ -f "$BIN" ] || { echo "binary missing: $BIN" >&2; exit 1; }

echo "== assemble package tree =="
QML_SRC="$REPO_ROOT/crates/ut/qml"
rm -rf "$STAGE"
mkdir -p "$STAGE/bin" "$STAGE/qml" "$STAGE/assets" "$STAGE/apparmor" "$DIST"
cp "$BIN" "$STAGE/bin/airsim-ut"
chmod 755 "$STAGE/bin/airsim-ut"
cp "$PKG_SRC"/manifest.json "$STAGE/"
cp "$PKG_SRC"/AirSIM.desktop "$STAGE/"
cp "$PKG_SRC"/apparmor/apparmor.json "$STAGE/apparmor/"
for f in "$QML_SRC"/*.qml "$QML_SRC"/*.js; do
    [ -e "$f" ] || { echo "missing QML asset: $f" >&2; exit 1; }
    cp "$f" "$STAGE/qml/"
done
cp "$PKG_SRC"/assets/icon.png "$STAGE/assets/"

echo "== sanity checks on staged files =="
[ -x "$STAGE/bin/airsim-ut" ] || { echo "staged binary missing" >&2; exit 1; }
for f in qml/Main.qml qml/api.js qml/TabsPage.qml qml/DialPad.qml \
         qml/RecentsPane.qml qml/MessagesPane.qml qml/ConversationPage.qml \
         qml/ComposePage.qml qml/PairPage.qml qml/SettingsPage.qml \
         qml/ContactsPane.qml qml/ContactDetailPage.qml qml/ContactsEngine.qml \
         qml/ContactsGalera.qml qml/ContactLookup.js qml/Field.qml \
         qml/ScreenKeep.qml qml/Translation.js \
         AirSIM.desktop apparmor/apparmor.json assets/icon.png; do
    [ -s "$STAGE/$f" ] || { echo "staged file missing/empty: $f" >&2; exit 1; }
done
python3 - "$STAGE/manifest.json" <<'EOF'
import json, sys, os
m = json.load(open(sys.argv[1]))
with open(os.path.join(os.path.dirname(sys.argv[1]), 'bin/airsim-ut'), 'rb') as binary:
    header = binary.read(52)
# ELF32 little-endian, EM_ARM, EF_ARM_ABI_FLOAT_HARD.
if (len(header) != 52 or header[:6] != b'\x7fELF\x01\x01'
        or header[18:20] != b'\x28\x00'
        or (int.from_bytes(header[36:40], 'little') & 0x600) != 0x400):
    sys.exit('staged binary is not armhf')
assert m["architecture"] == "armhf", m["architecture"]
assert m["framework"].startswith("ubuntu-sdk-16.04"), m["framework"]
for hook, kinds in m["hooks"].items():
    for _, rel in kinds.items():
        assert os.path.isfile(os.path.join(os.path.dirname(sys.argv[1]), rel)), rel
print("manifest OK:", m["name"], m["version"], m["architecture"], m["framework"])
EOF

echo "== click build =="
OUT=$(mktemp -d "$DIST/.build.XXXXXX")
trap 'rm -rf "$OUT"' EXIT
( cd "$OUT" && click build "$STAGE" )
set -- "$OUT"/com.tooktang.airsim_*_armhf.click
[ "$#" -eq 1 ] && [ -s "$1" ] || { echo 'expected one armhf click' >&2; exit 1; }
CLICK=$1
click info "$CLICK" | python3 -c 'import json,sys; m=json.load(sys.stdin); expected=json.load(open(sys.argv[1])); assert all(m[k]==expected[k] for k in ("name","version","architecture","hooks"))' "$STAGE/manifest.json"
if ! click verify "$CLICK"; then
    echo "WARN: click verify failed (expected for unsigned local builds)" >&2
fi
mv -f "$CLICK" "$DIST/"
echo "built $DIST/${CLICK##*/}"
