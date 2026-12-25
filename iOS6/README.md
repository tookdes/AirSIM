# AirSIM iOS 6 (ARMv7) 客户端

基于 Objective-C + C 为 **iOS 6.0+ (ARMv7)** 完整重写的 AirSIM 客户端，通过 Theos 与 `iPhoneOS10.3.sdk` 构建，并静态链接 **mbedTLS 2.28.9** 以在老旧系统上支持现代 TLS 1.2、X25519、HKDF-SHA256 与 AES-256-GCM。

## 支持功能

- **本地双通道**：
  - **VoWLAN**：Bonjour (`_airsim-vowlan._tcp`) 自动发现、手动 IP / 自建 TLS 1.2 域名直连、HMAC-SHA256 请求签名、`/api/events` 长轮询、8 kHz PCM 全双工 TCP/TLS 语音流。
  - **VoBLE**：CoreBluetooth Central (GATT `7E57A000..007`)、X25519 + HKDF-SHA256 6 位 SAS 配对、控制封包签名、G.711 μ-law + AES-256-GCM 蓝牙全双工语音与短信。
- **云中继 (HTTPS + WSS)**：基于 mbedTLS 1.2 + 内置 Mozilla CA (`cacert.pem`)，支持设备注册、状态轮询（含 HTTP 429 退避）、指令队列 (`/v2/commands/enqueue` & `result`)、通话控制 (`/v2/calls/.../actions`)、WSS 8 kHz PCM 媒体通道与 6 步自检。
- **音频与系统集成**：`AudioToolbox` `VoiceProcessingIO`（硬件回声消除）、`AVAudioSession` 免提/静音控制、`AddressBook` 通讯录匹配、`UILocalNotification` 来电/短信提醒、iOS 6 原生 `setKeepAliveTimeout:600` 后台 VoIP 保活、Keychain + 私有沙盒 `0600` 凭据回退存储。

## 构建方法

```sh
export THEOS="/Volumes/Optane/theos"
export PATH="/opt/homebrew/bin:$THEOS/bin:$PATH"
cd iOS6
make clean && make package FINALPACKAGE=1
```

生成的安装包位于 `iOS6/packages/com.airsim.ios6_1.0.0_iphoneos-arm.deb`。

本地构建使用 [iOS 6「电话」未裁剪图标](https://github.com/zagnut531/iOS-6-Icons/blob/09c8200a6fc8c6a0b27a0d0ce173d3b8859c7eba/iPhone%20%26%20iPod%20touch/Uncropped%20icons/Phone.PNG)（版权归 Apple 所有）。四个尺寸均保留原图高光和底部阴影，`UIPrerenderedIcon` 设为 `true`，避免系统重复添加高光。

桌面显示名为「电话」，安装包和应用标识仍为 `com.airsim.ios6`，与系统电话独立。底部四个标签使用 `Resources/Tab*.png` 的 1×、2× 透明蒙版，由 iOS 6 绘制选中和未选中效果。拨号、通话记录蒙版取自本机 iOS 6.1.4 的 MobilePhone（版权归 Apple 所有）。

拨号页使用同一台 iPhone 5 上的 MobilePhone 数字键、显示区和操作键素材（版权归 Apple 所有）。`DialKeys.png` 与 `DialKeysDown.png` 是按原始像素切分的正常、按下两套图，均为 640×773，不要作为普通 @2x 图片缩放。左下角选择 SIM，右上角刷新连接，空号码时长按 0 输入 `+`，长按退格清空。

通话中的拨号盘使用本机 iOS 6.1.4 TelephonyUI 和 MobilePhone 素材（版权归 Apple 所有）。`InCallPad.png` / `InCallPadDown.png` 是 568×476 的正常、按下两套原图，与拨号首页分开。按下单键立即变蓝，松开后保留约 0.1 秒；仅在键内松开时发送一次 DTMF，蓝色仅表示本地按键反馈，不代表对端确认。通话时可用「隐藏键盘」收起，静音、免提和挂断始终保留。

### 通话键盘离线验收

在已设置 Theos 的 `iOS6` 目录执行 `make -C Tests all FINALPACKAGE=1 DEBUG=0`，将 `Tests/.theos/KeypadTest.app` 复制到测试机临时目录，不要覆盖正式应用。以 `mobile` 用户在可写的空目录中运行该包内的 `KeypadTest`。它用模拟通话检查 12 键、连按、取消、收起和来电切换，输出 `controls.png`、`normal.png` 和 `pressed.png`。测试不连接安卓、不拨打电话，不能代替真实语音菜单验收。

协议兼容离线验收：`make -C Tests CompatTest FINALPACKAGE=1 DEBUG=0`，把 `Tests/.theos/CompatTest` 拷到测试机后直接运行。它核对旧版 PCM 握手、新版通话绑定握手、拨号回执、配对回执、蓝牙控制封包签名和短信字段，不联网、不改已有配对。

## 部署到 iOS 6 越狱设备

```sh
# 1. 传输 deb（注意 -O 强制旧版 SCP 协议）
scp -O -oHostKeyAlgorithms=+ssh-rsa -oPubkeyAcceptedAlgorithms=+ssh-rsa -oStrictHostKeyChecking=no \
  packages/com.airsim.ios6_1.0.0_iphoneos-arm.deb root@<DEVICE_IP>:/tmp/

# 2. SSH 登录安装并刷新 SpringBoard 图标缓存
ssh -oHostKeyAlgorithms=+ssh-rsa -oPubkeyAcceptedAlgorithms=+ssh-rsa -oStrictHostKeyChecking=no root@<DEVICE_IP> \
  "dpkg -i /tmp/com.airsim.ios6_1.0.0_iphoneos-arm.deb && su mobile -c /usr/bin/uicache"
```
