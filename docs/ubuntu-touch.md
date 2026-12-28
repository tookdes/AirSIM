# AirSIM on Ubuntu Touch (16.04, armhf)

Local VoWLAN client (click 0.1.4). The iOS SwiftUI app cannot run here (no Swift toolchain,
no CallKit/PushKit). This port keeps the Android Standalone APK unchanged and
speaks the existing pairing, HMAC control, and 8 kHz PCM protocols.

```
qmlscene (QML / UITK 1.3)
    拨号 / 最近 / 短信 / 通讯录 / 通话中 / 配对 / 设置
            │  HTTP JSON  127.0.0.1:48340–48355 (or an ephemeral fallback)
            ▼
airsim-ut (Rust --no-ui)
    pairing   X25519 / AES-GCM / 六位码
    vowlan    HMAC HTTP + 事件长轮询
    pcm       TCP AIRSIMVWL1，或新版安卓的通话绑定 AIRSIMVWL2 + AIRSIMREADY
    audio     PulseAudio 48 kHz ↔ 8 kHz s16le
```

`bin/airsim-ut` starts a `--no-ui` child, then `exec`s `qmlscene` so Unity's
splash tracks the Mir surface. The backend returns a private session-file path
through the child pipe after it binds. QML reads the actual loopback port and
one-run bearer together via a local file URL; it never scans other listeners.
The file is created with mode `0600` under the app data directory and removed
on UI readiness or after 45 seconds. An abrupt kill before cleanup can leave an
inert file; the next launch generates a different credential. The bearer is not
in qmlscene arguments or logs. Headless `--no-ui` runs without the UI handoff
can still use `AIRSIM_API_TOKEN`. PCM never crosses the localhost JSON bridge.

## Package layout

| file | purpose |
| --- | --- |
| `ut/manifest.json` | click: `com.tooktang.airsim`, framework `ubuntu-sdk-16.04`, arch `armhf` |
| `ut/AirSIM.desktop` | `Exec=bin/airsim-ut` |
| `ut/apparmor/apparmor.json` | `ubuntu-sdk` + `networking` `audio` `microphone` `keep-display-on` `contacts` |
| `crates/ut/qml/` | UITK front-end |
| `ut/build.sh` | tests + click |

## Building on-device

```sh
. ~/Env/env.sh
ut/build.sh
ut/install.sh
```

The build checks the staged executable for little-endian ARM ELF32 and the
hard-float ABI before creating the click. Older packages are retained; install
and verify select the exact armhf version in `ut/manifest.json`.

Headless smoke:

```sh
QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software AIRSIM_DUMP_TREE=1 \
  target/release/airsim-ut --mock-server --smoke-test 8
```

## First-run pairing

1. On Android AirSIM, open the two-minute pairing window.
2. On this phone, Settings → Pair Android. Enter the Android IPv4, pairing
   port, and six-digit code. Bonjour discovery is not in this release.
3. Wait until the status bar shows VoWLAN online, then dial or send SMS.

Private IPv4 (`10/8`, `172.16/12`, `192.168/16`) and Tailscale `100.64/10`
are accepted. Public addresses are rejected.

## Background calls

Click apps cannot write `com.canonical.qtmir lifecycle-exempt-appids`. During
a call the UI disables the screen saver. To keep the process running after
the shell backgrounds it, add `com.tooktang.airsim_AirSIM` in UT Tweak Tool
→ Apps → Prevent app suspension.

There is no PushKit. Incoming ringing while the app is killed or the screen
is locked is not equivalent to iPhone CallKit.

Protocol notes for Android 0.9.12: incoming calls use wire state `incoming`
(not `ringing`). New Standalone gateways may advertise `canonical_call_ids`
and `call_scoped_pcm_version=2`; gateways with a verified identity but without
those capabilities keep the V1 handshake. Only locally placed or answered calls
open audio. A 2xx response is insufficient: dial, answer, reject, hangup and
DTMF require `dialing`, `answered`, `rejected`, `hung_up` and `sent` respectively
to be boolean true. An AVF `deduplicated` dial does not grant ownership.
Recovery is bounded and requires the same V2 call identity. A
verified pairing without ports is offline; if no previous route to this same
phone is available, reopen the Android pairing window and pair manually once
its gateway is ready. No Bonjour port guessing is performed. Pairing while
Android is in a call fails cleanly with HTTP 409 without replacing credentials.
When Android reports multiple `sim_slots`, dial and SMS requests can pass an
explicit `sim_account`, and incoming SMS threads suggest the matching reply SIM
when line metadata uniquely identifies it.

## Host regression checks

```sh
cargo test --release --locked --workspace --offline
cargo build --release --locked --offline -p ut
node ut/test-bridge.mjs
```

With the locked dependencies cached, these run without an Android phone. The
Node 18+ test runs `api.js` with an XHR adapter against a real loopback socket
and a mock backend. It checks the 0600 handoff, removal on UI readiness,
authorization, dial, stale call IDs, answer, DTMF, mute and SMS. It does not
render the Ubuntu UI or test PulseAudio. Non-Linux builds reject live audio;
mock mode uses in-memory fixtures only. On Linux every audio run has its own
socket and cancellation flags. Hanging up shuts down the socket without waiting
for a suspended PulseAudio worker, and a late worker cannot resume a new call.

Inbox delivery IDs are acknowledged in batches only after durable storage or
an explicit deletion. This matters for AVF, where an ACK can delete SIM/ME
messages. A damaged store is not replaced with an empty one. Call history and
message identities are scoped to the paired agent.

Before relying on a new build, test the actual armhf click, Ubuntu Components,
contacts permission, microphone and two-way audio on the phone. Verify a real
incoming call, hold/resume, hangup, reconnect, and persistence across restarts.

## Out of scope (this release)

CallKit / lock-screen system UI, Apple Watch, Live Activity, widgets, cloud
Relay / APNs, VoBLE, speakerphone AEC, emergency calling.

The contacts tab is read-only. It uses the system `galera` address book
(`Ubuntu.Contacts` / `QtContacts`) after Trust Store grants access. The
`contacts` AppArmor group is reserved on 16.04, so sideload with
`--allow-untrusted` works; OpenStore review would not. Names are matched
locally for recents, SMS, and the in-app incoming call page.

The launcher icon is the webOS phone glyph from `webOS-theme/icons/Phone.png`.
