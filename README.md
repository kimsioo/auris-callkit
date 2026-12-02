# auris-callkit

Auris 的手机端核心：用 CallKit 让 AI 真的打电话给你。

本仓库只放两件事：**来电接入**和**语音播放**。界面、引导流程、配色一概不包含。

服务端在 [auris-core](https://github.com/kimsioo/auris-core)。

> 本仓库为参赛项目 Auris 的核心模块，独立开源用于佐证自主设计与实现。

## 为什么用 CallKit

普通 App 的「语音对话」只能做到「你打开 App，按住说话」。

CallKit 不一样：它调的是系统级来电界面，锁屏、勿扰、耳机、车载都能接，接起来就是电话，不是录音框。

差别在于：AI 可以**主动找你**，而不是等你打开 App。

## 工作流程

```
服务端 /ring 挂一个待拨号标记
        │
        ▼
手机端每 3 秒轮询 /check
        │
        ▼
拿到 callId → CXProvider.reportNewIncomingCall()
        │
        ▼
系统弹出全屏来电界面
        │
        ▼
用户接听 → AVAudioSession 切到 voiceChat → 请求 /say 拿语音播放
```

## 接入自己的 App

1. 把 `Sources/AurisCallKit.swift` 拖进你的工程。
2. 把 `Sources/AurisCallKit.entitlements` 里的 `com.apple.developer.pushkit.unrestricted-voip` 合到你的 entitlements（没有这个键，CallKit 用不了）。
3. 在 Info.plist 里加 `UIBackgroundModes`：`audio`、`voip`。
4. App 启动时：

```swift
let settings = CallSettings()
let call = CallCenter()
call.settings = settings
call.startPolling()
```

5. 填好服务端地址与口令，点「打给我」就能试。

## 接口约定

服务端需要提供三个路由：

| 路由 | 作用 |
|---|---|
| `GET /check` | 返回 `{ pending: { callId } }` 或 `{ pending: null }` |
| `GET /say?text=...` | 返回音频字节（audio/mpeg） |
| `GET /clear` | 清掉待拨号标记，避免重复响铃 |

口令通过 `x-vox-token` 请求头传递。

## 当前边界

- 本仓库当前只包含**下行**（服务端 → 手机）。上行音频采集（麦克风 → 服务端）尚未实现，在后续版本补上。
- 来电唤醒目前用**轮询**（每 3 秒一次），不是推送。延迟上限 3 秒。
- CallKit 需要真机调试，模拟器不会弹来电界面。

## 后续计划

以下三项需要 Apple 开发者账号（个人开发者计划），开通后即补：

1. **PushKit VoIP 推送替代轮询**。用 `PKPushRegistry` 接收 voip 推送，服务端一个请求就能让手机即时响铃，延迟从 3 秒降到即时。
2. **上行音频采集**。用 `AVAudioEngine` 取麦克风流，按帧上行，与服务端的全双工管线对接。
3. **灵动岛与锁屏状态**。通话中在灵动岛显示波形和时长。

在开发者账号到位前，本仓库用轮询实现同等功能，只是延迟不同。

## 许可

MIT。见 [LICENSE](./LICENSE)。
