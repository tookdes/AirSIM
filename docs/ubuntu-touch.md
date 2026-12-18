# AirSIM on Ubuntu Touch (16.04, armhf)

Local VoWLAN client. The iOS SwiftUI app cannot run here (no Swift toolchain,
no CallKit/PushKit). This port keeps the Android Standalone APK unchanged and
speaks the existing pairing, HMAC control, and 8 kHz PCM protocols.

```
qmlscene (QML / UITK 1.3)
    拨号 / 最近 / 短信 / 通讯录 / 通话中 / 配对 / 设置
            │  HTTP JSON  127.0.0.1:48340–48355
            ▼
airsim-ut (Rust --no-ui)
    pairing   X25519 / AES-GCM / 六位码
    vowlan    HMAC HTTP + 事件长轮询
    pcm       TCP AIRSIMVWL1 / AIRSIMREADY + 双向 20 ms 帧
    audio     PulseAudio 48 kHz ↔ 8 kHz s16le
```

`bin/airsim-ut` starts a `--no-ui` child, then `exec`s `qmlscene` so Unity's
splash tracks the Mir surface. PCM never crosses the localhost JSON bridge.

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

## Out of scope (this release)

CallKit / lock-screen system UI, Apple Watch, Live Activity, widgets, cloud
Relay / APNs, VoBLE, speakerphone AEC, emergency calling.

The contacts tab is read-only. It uses the system `galera` address book
(`Ubuntu.Contacts` / `QtContacts`) after Trust Store grants access. The
`contacts` AppArmor group is reserved on 16.04, so sideload with
`--allow-untrusted` works; OpenStore review would not. Names are matched
locally for recents, SMS, and the in-app incoming call page.

The launcher icon is the webOS phone glyph from `webOS-theme/icons/Phone.png`.
