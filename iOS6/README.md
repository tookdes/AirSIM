# AirSIM iOS 6 (ARMv7) 客户端

基于 Objective-C + C 为 **iOS 6.0+ (ARMv7)** 完整重写的 AirSIM 客户端，通过 Theos 与 `iPhoneOS10.3.sdk` 构建，并静态链接 **mbedTLS 2.28.9** 以在老旧系统上支持现代 TLS 1.2、X25519、HKDF-SHA256 与 AES-256-GCM。

## 支持功能

- **本地双通道**：
  - **VoWLAN**：Bonjour (`_airsim-vowlan._tcp`) 自动发现、手动 IP / 自建 TLS 1.2 域名直连、HMAC-SHA256 请求签名、`/api/events` 长轮询、8 kHz PCM 全双工 TCP/TLS 语音流。
  - **VoBLE（实验性）**：CoreBluetooth Central、六位 SAS 核对、控制消息认证、G.711 μ-law + AES-256-GCM 语音与短信。控制配对成功不等于音频可用；若单次 ATT 写入只能容纳 20 字节，音频帧会超过安卓的 64 分片上限，客户端会拒绝启动该语音流。
- **云中继（实验性，仅已有身份）**：用 TLS 1.2 和内置 CA 访问 HTTPS / WSS。保留认证状态查询、定向指令及回执、通话控制、8 kHz PCM 和只读六步自检。凭据按 HTTPS 来源隔离；目标不明确时不自动选另一台安卓。标准 Worker 和 Standalone 云注册需要真实 APNs token，本客户端没有该 token，**新配对仅配置本地通道**。自检不会注册、替换令牌或发起通话，也不提供云端来电推送。
- **音频与系统集成**：`AudioToolbox` `VoiceProcessingIO`（硬件回声消除）、`AVAudioSession` 免提/静音控制、`AddressBook` 通讯录匹配、`UILocalNotification` 来电/短信提醒、iOS 6 原生 `setKeepAliveTimeout:600` 后台 VoIP 保活、Keychain + 私有沙盒 `0600` 凭据回退存储。

### 1.0.1 的兼容性边界

对照 Android 0.9.12 的网关与 AVF 实现，只有本机发起或接听并核对归属的通话才会打开语音通道。切换设备或网络不应把旧回调、按键或麦克风带入另一通电话。挂断未确认时请核对安卓电话状态；不要重复拨号。安卓通话中打开配对将收到 HTTP 409 并保留现有凭据。紧急呼叫请直接使用系统电话。

收件按设备和投递 ID 去重。先私有写盘，再分批确认；AVF 收到确认后可能删除 SIM/ME 上的原短信。记录损坏或写盘失败时不确认新收件。删除标记先于历史清理保存，避免重启后恢复已删内容。多卡设备支持解析 `sim_slot` / `sim_sub_id` / `sim_number` / `sim_carrier` 线路标识，并在短信对话页按原接收卡建议回复线路或手动切换发送卡。

## 构建方法

```sh
export THEOS="/Volumes/Optane/theos"
export PATH="/opt/homebrew/bin:$THEOS/bin:$PATH"
cd iOS6
make clean FINALPACKAGE=1 DEBUG=0
make package FINALPACKAGE=1 DEBUG=0
```

生成的越狱安装包位于 `iOS6/packages/com.airsim.ios6_1.0.1_iphoneos-arm.deb`。它使用 Theos / ldid 签名，不是 Apple 分发签名。

本地构建使用 [iOS 6「电话」未裁剪图标](https://github.com/zagnut531/iOS-6-Icons/blob/09c8200a6fc8c6a0b27a0d0ce173d3b8859c7eba/iPhone%20%26%20iPod%20touch/Uncropped%20icons/Phone.PNG)（版权归 Apple 所有）。四个尺寸均保留原图高光和底部阴影，`UIPrerenderedIcon` 设为 `true`，避免系统重复添加高光。

桌面显示名为「电话」，安装包和应用标识仍为 `com.airsim.ios6`，与系统电话独立。底部四个标签使用 `Resources/Tab*.png` 的 1×、2× 透明蒙版，由 iOS 6 绘制选中和未选中效果。拨号、通话记录蒙版取自本机 iOS 6.1.4 的 MobilePhone（版权归 Apple 所有）。

拨号页使用同一台 iPhone 5 上的 MobilePhone 数字键、显示区和操作键素材（版权归 Apple 所有）。`DialKeys.png` 与 `DialKeysDown.png` 是按原始像素切分的正常、按下两套图，均为 640×773，不要作为普通 @2x 图片缩放。左下角选择 SIM，右上角刷新连接，空号码时长按 0 输入 `+`，长按退格清空。

通话中的拨号盘使用本机 iOS 6.1.4 TelephonyUI 和 MobilePhone 素材（版权归 Apple 所有）。`InCallPad.png` / `InCallPadDown.png` 是 568×476 的正常、按下两套原图，与拨号首页分开。按下单键立即变蓝，松开后保留约 0.1 秒；仅在键内松开时发送一次 DTMF，蓝色仅表示本地按键反馈，不代表对端确认。通话时可用「隐藏键盘」收起，静音、免提和挂断始终保留。

### 通话键盘离线验收

在已设置 Theos 的 `iOS6` 目录执行 `make -C Tests all FINALPACKAGE=1 DEBUG=0`，将 `Tests/.theos/KeypadTest.app` 复制到测试机临时目录，不要覆盖正式应用。以 `mobile` 用户在可写的空目录中运行该包内的 `KeypadTest`。它用模拟通话检查 12 键、连按、取消、收起和来电切换，输出 `controls.png`、`normal.png` 和 `pressed.png`。测试不连接安卓、不拨打电话，不能代替真实语音菜单验收。

### 协议与存储离线验收

在 `iOS6` 目录执行 `make -C Tests all FINALPACKAGE=1 DEBUG=0`，将 `Tests/.theos/CompatTest` 单独复制到测试机运行。它使用临时存储和模拟音频，不访问实际配对和短信。1.0.1 的 60 项断言包括 V1/V2 握手、配对与拨号回执、通话归属、HTTP 分块与截断、WebSocket 升级、短信写盘失败与删除恢复、蓝牙认证和分片。

在 Mac 上可用为本机编译的 mbedTLS 2.28.9 Release 静态库复跑同一组断言。`MBEDTLS_SRC` 指向该版本源码，`MBEDTLS_BUILD` 指向对应 CMake 构建目录，不能直接链接 `Vendor` 中的 ARMv7 库：

```sh
(
  set -e
  scratch=$(mktemp -d)
  trap 'rm -rf "$scratch"' EXIT
  xcrun clang -O2 -DNDEBUG -fobjc-arc -fblocks -Wall -Werror -Wno-deprecated-declarations \
    -I"$MBEDTLS_SRC/include" -ISources Tests/{CompatProtocol,OfflineRegression}.m \
    Sources/{ASCrypto,ASVoWLANAuth,ASKeychainStore,ASModels,ASVoBLEProtocol,ASVoWLANRoute,ASTLSTransport,ASLocalHistoryStore,ASPrivateFile,ASVoWLANClient,ASSamsungPairingClient}.m \
    -framework Foundation -framework Security -framework CFNetwork \
    -L"$MBEDTLS_BUILD/library" -lmbedtls -lmbedx509 -lmbedcrypto -o "$scratch/compat"
  "$scratch/compat"
)
```

以上不是实机通话验收。升级后需要重新验证：旧配对重连、来电接听与拒接、拨出后立即挂断、保持恢复、双向声音、静音、DTMF、短信重启去重。蓝牙需另测实际 ATT 分片与吞吐；中继需已有可认证身份、在线目标和真实网络。

## 部署到 iOS 6 越狱设备

```sh
# 先核对设备主机密钥；旧设备可能需要 -O 使用旧版 SCP 协议。
pkg=com.airsim.ios6_1.0.1_iphoneos-arm.deb
scp -O -oHostKeyAlgorithms=+ssh-rsa -oPubkeyAcceptedAlgorithms=+ssh-rsa \
  "packages/$pkg" "root@${DEVICE_IP:?请设置设备地址}:/tmp/"
ssh -oHostKeyAlgorithms=+ssh-rsa -oPubkeyAcceptedAlgorithms=+ssh-rsa "root@$DEVICE_IP" \
  "dpkg -i /tmp/$pkg && su mobile -c /usr/bin/uicache"
```
