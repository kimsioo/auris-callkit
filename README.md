# auris-callkit

Auris 的手机端核心：用 CallKit 让 AI 真的打电话给你，并且听得见你说话。

本仓库只放三件事：**来电接入**、**麦克风上行**、**语音下行**。界面、引导流程、配色一概不包含。

服务端在 [auris-core](https://github.com/kimsioo/auris-core)。

> 本仓库为参赛项目 Auris 的核心模块，独立开源用于佐证自主设计与实现。

## 为什么用 CallKit

普通 App 的「语音对话」只能做到「你打开 App，按住说话」。

CallKit 不一样：它调的是系统级来电界面，锁屏、勿扰、耳机、车载都能接，接起来就是电话，不是录音框。

差别在于：AI 可以**主动找你**，而不是等你打开 App。

## 工作流程

```
服务端发起通话
   │  VoIP 推送（主）或者轮询 /check（备用）
   ▼
CXProvider.reportNewIncomingCall()
   │
   ▼
系统弹出全屏来电界面
   │
   ▼
用户接听
   ├─► AVAudioEngine 取麦克风 → 16kHz / 单声道 / Int16 → 每 320ms 一帧 → ws /stream
   └─► ws /say 收 PCM 块 → AVAudioPlayerNode 边收边播
   │
   ▼
挂断 → 关麦、关流、释放缓冲
```

上行和下行是两条独立连接：说话不会被回放卡住，回放也不会堵住采集。

## 采集中断恢复

CallKit 环境下的麦克风采集有三个坑，不处理就会永久静音：

1. **通话中来真电话、切后台** → AVAudioSession 中断，tap 直接死。Apple 开发者论坛上反复出现的 561145187 就是这种。
2. **插耳机、接蓝牙** → 路由变化，engine 配置跟着变，原来的 tap 格式对不上了。
3. **AI 说话时上行被自己的声音堵住** → 不开回声消除，用户插话时 tap 会吐空块。

现在三处都接上了：`interruptionNotification`、`routeChangeNotification`、`AVAudioEngineConfigurationChange`，任一触发就停引擎、重开会话、重装 tap；回声消除用 `inputNode.setVoiceProcessingEnabled(true)`，开不了就退回 session 的 voiceChat 模式。

重建有 200ms 防抖，短时间多次触发只跑一次。

## 六个模块

| 文件 | 管什么 |
|---|---|
| `AurisCallKit.swift` | CallCenter：来电、接听、挂断，把上下行两条流接在通话生命周期上 |
| `AudioCapture.swift` | 麦克风采集：重采样到 16k 单声道，按 320ms 切帧，负责中断恢复与 AEC |
| `AudioUpstream.swift` | 上行通道：PCM 帧走 ws `/stream`，断线重连三次 |
| `SayChannel.swift` | 下行通道：发文本，收 PCM 块 |
| `AudioPlayerStream.swift` | 流式播放：收一块排一块，不等整句 |
| `PushKitBridge.swift` | VoIP 推送：替掉轮询，延迟从 3 秒降到即时 |

## 接入自己的 App

1. 把 `Sources/` 下的文件拖进你的工程。
2. 把 `Sources/AurisCallKit.entitlements` 里的 `com.apple.developer.pushkit.unrestricted-voip` 合到你的 entitlements（没有这个键，CallKit 用不了）。
3. 在 Info.plist 里加 `UIBackgroundModes`：`audio`、`voip`，还有 `NSMicrophoneUsageDescription`（少了它，接听后一开麦就会被系统 TCC 杀掉，SIGABRT）。
4. App 启动时：

```swift
let settings = CallSettings()
let call = CallCenter()
call.settings = settings
call.registerPush()        // 拿到 VoIP token，交给服务端保存
call.startPolling()        // 推送不可用时的兼底，不需要可以不开
```

5. 填好服务端地址与口令，点「打给我」就能试。

## 接口约定

| 路由 | 方式 | 作用 |
|---|---|---|
| `/stream?session=x` | WebSocket | 上行：推 16k 单声道 PCM 帧；收 `turn` / `reply` / `error` |
| `/say` | WebSocket | 下行：发 `{"type":"say","text":"..."}`；收 PCM 二进制块 + `begin` / `end` |
| `/check` | GET | 备用轮询：返回 `{ pending: { callId } }` 或 `{ pending: null }` |
| `/clear` | GET | 清掉待拨号标记，避免重复响铃 |
| `/say?text=...` | GET | 旧路：整段合成后返回音频字节（流式不可用时回退） |

口令通过 `x-vox-token` 请求头传递。

## 当前边界

- CallKit 与 PushKit 都需要**真机调试**，模拟器不会弹来电界面，也拿不到 voip token。
- VoIP 推送需要 Apple 开发者账号（个人开发者计划）和 APNs 证书，证书还没配。代码就位，链路未通。
- 鉴权只有一个静态口令 `x-vox-token`，生产级需要 TLS、令牌轮换、重放防护。
- 静音判定在服务端（700ms），客户端不做 VAD。
- `NSMicrophoneUsageDescription` 必须写：不写不会报错，是接听之后 didActivate 一开麦就被 TCC 杀。
- 上行还是裸 PCM over ws，没上 Opus。一秒 32KB，蜂窝网络下不保险。
- 中断恢复和 AEC 的代码就位，但**没在真机上跑过**。通话中来一通真电话能不能自己恢复，得实测。

## 下一步

1. 上行换 Opus 编码，或者直接上 WebRTC。
2. 灵动岛与锁屏状态：通话中显示波形和时长。
3. 蓝牙切换：从耳机切到外放时不断流。
4. 网络抖动下的抖动缓冲，避免弱网下语音卡顿。

## 许可

MIT。见 [LICENSE](./LICENSE)。
