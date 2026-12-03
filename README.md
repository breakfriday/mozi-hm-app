# 声桥 · Gruvbox 麦克风

HarmonyOS 原生 ArkTS / ArkUI 应用。支持鸿蒙手机和平板。将设备麦克风采集的声音，通过 WebSocket 实时发送到指定服务器。

## 使用

1. 在 DevEco Studio 中打开项目，运行 `entry` 到设备。
2. 点击首页「配置」，填写服务器 IP（或主机名）、端口及路径，点击「保存配置」。IPv6 地址使用方括号，例如 `[::1]`。
3. 手机与服务器应网络互通。局域网测试填电脑的局域网 IP，默认 `192.168.1.100:8080` 是示例地址。
4. 点击「开始采集」，允许麦克风权限后即刻开启本地麦克风采集与实时 **FFT 频域频谱可视化**；应用将同时异步连接 WebSocket 服务器。
5. **离线可用**：即使服务器未启动、地址不可达、连接超时或中途断网，本地音频采集与频域波形展示依然正常运行，不会中断录音；可随时点击「重连」或修改配置保存以恢复推流。
6. 点击「停止采集」关闭麦克风和连接。切到后台或系统音频中断时会自动停止采集。

支持 WS / WSS；WSS 服务应使用设备信任的 TLS 证书。配置保存在应用 Preferences 中。连接超时为 10 秒。网络积压达到 16 个未完成发送请求时仅断开 WS 推流，保留本地采集。

## 服务端协议

- 客户端连接：`ws://<IP>:<端口>/<路径>`，也支持 `wss://`。
- 每条消息为 **二进制原始 PCM**，无 JSON 握手、无 WAV 文件头、无 Base64 编码。
- 固定格式：**16000 Hz / 单声道 / signed 16-bit little-endian（S16LE）**。
- 音频负载约 32000 字节/秒，帧长度由设备的采集回调决定，不应假设固定帧长。
- 按接收顺序拼接二进制消息即可得到 PCM 流；连接关闭表示本次会话结束。
- 界面发送量统计的是 WebSocket 发送成功的字节数，不代表服务端已持久化或播放。
- 服务端无需发送确认消息。本版本不包含鉴权、自定义请求头或后台持续采集。

若服务端将音频保存为 `capture.pcm`，可使用 `ffplay -f s16le -ar 16000 -ac 1 capture.pcm` 播放，或使用 `ffmpeg -f s16le -ar 16000 -ac 1 -i capture.pcm capture.wav` 转成 WAV。

## 隔空投送协议（DROP）

同一 `IP:端口` 下复用 WebSocket 文本帧与 HTTP 接口，互不阻塞音频流：

- **发送文本 / 链接（手机 → 服务端）**：
  - 优先通过 WebSocket **Text Frame** 发送 JSON：`{"type":"text","id":"txt_...","text":"https://...","isLink":true,"timestamp":...}`。
  - 若 WS 未连接，自动回退调用 `POST http(s)://<IP>:<端口>/share`（JSON Body 同上）。
- **上传图片 / 文件（手机 → 服务端）**：
  - `POST http(s)://<IP>:<端口>/upload`，`multipart/form-data`（字段名 `file`，Header 附带 `X-File-Name` URL 编码文件名与 `X-Drop-Id`）。
- **推送内容到手机（服务端 → 手机，通过 WebSocket Text Frame）**：
  - 推送文本或链接：`{"type":"text","id":"...","text":"https://example.com"}`（纯文本非 JSON 字符串也可直接识别）。
  - 推送图片或文件：`{"type":"file","id":"...","name":"demo.png","size":204800,"mime":"image/png","url":"/files/demo.png"}`（`url` 支持相对路径或完整 HTTP URL，手机端可直接预览图片并保存到系统文件管理）。

## 代码

- `entry/src/main/ets/pages/Index.ets`：Gruvbox 双页签（`MIC · 拾音` / `DROP · 投送`）、频谱仪与双向收发列表。
- `entry/src/main/ets/services/BridgeSocket.ets`：共享 WebSocket 总线（二进制音频推流 + JSON 文本信令双向收发）。
- `entry/src/main/ets/services/DropService.ets`：链接分享、系统相册/文件选择器、流式上传进度、远端文件下载落盘。
- `entry/src/main/ets/services/MicrophoneStream.ets`：运行时权限、AudioCapturer 本地采集与音频推流解耦。
- `entry/src/main/ets/services/SpectrumAnalyzer.ets`：512 点 Hann 窗基 2 FFT、去直流、对数频带聚合与阻尼平滑。
- `entry/src/main/ets/entryability/EntryAbility.ets`：前后台状态通知及系统栏配色。

采集使用官方 [AudioCapturer readData 接口](https://developer.huawei.com/consumer/en/doc/harmonyos-references/arkts-apis-audio-audiocapturer/)。应用声明 INTERNET 与 MICROPHONE 权限。

## 构建

首次克隆后，先复制项目构建配置：

```sh
cp build-profile.example.json5 build-profile.json5
```

然后在 DevEco Studio 中配置自己的签名信息。根目录 `build-profile.json5` 含本机签名配置，已被 Git 忽略；SDK、产品或构建模式变更需要同步到不含签名信息的 `build-profile.example.json5`。模块级 `entry/build-profile.json5` 正常提交。

使用项目指定的 HarmonyOS 6.0.2 / API 22 SDK，建议直接在 DevEco Studio 中构建。macOS 命令行示例（按本机安装路径调整）：

```sh
export DEVECO_SDK_HOME=/Applications/DevEco-Studio.app/Contents/sdk
export JAVA_HOME=/Applications/DevEco-Studio.app/Contents/jbr/Contents/Home
/Applications/DevEco-Studio.app/Contents/tools/hvigor/bin/hvigorw assembleHap --mode module -p module=entry@default -p product=default --no-daemon
```

签名依赖本机已配置的开发证书。真机验证需要检查授权/拒绝权限、真实声音接收、断网、重复启停、后台停止和配置重启恢复。

## 手机与平板适配

- 主模块及设备测试模块均声明 `phone`、`tablet`。
- 布局按实际可用窗口宽度适配，不依赖设备型号。窗口宽度小于 888vp 时使用居中单栏；达到 888vp 时（扣除左右边距后内容至少 840vp）使用主功能区 + 连接配置侧栏，页面最大宽度为 1200vp。
- 平板分屏缩窄后恢复单栏；页面保持可滚动，以便在低高度窗口中访问所有控件。
- 待真机/模拟器验证：手机回归、平板横竖屏、分屏拖动、软键盘输入、麦克风权限及录音、图片/文件选择和保存。声明设备类型并不替代设备兼容性测试。

## 扫码连接 Mozi Device Link

1. 在电脑端 Mozi 打开「设备互联服务（Device Link）」并开启服务，选择设备可访问的局域网 IP。
2. 手机/平板与电脑保持网络互通，在声桥连接区域点击「扫码连接 Mozi」，扫描电脑上的二维码（也支持系统扫码界面的相册入口）。
3. 应用校验 `mozi-device-link` v1 JSON 的主机、端口、路径及 WS 地址一致性后，保存配置并发起连接。以界面「WS · 已连接」为连接成功依据；扫码本身不代表服务可达。
4. 扫码取消或无效二维码不会覆盖原配置。采集中请先停止采集再扫码；扫码不会自动开启麦克风。

使用 Scan Kit 系统扫码页面，不自行创建相机采集会话；设备不支持时保留手动配置。只扫描可信电脑上的二维码。当前桌面端协议为局域网明文 WS/HTTP，不提供二维码身份认证，请在可信网络使用。首次使用及相机授权、横竖屏扫码、扫码后连接需在真机验证。
