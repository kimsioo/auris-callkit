import Foundation
import CallKit
import AVFoundation

/// 服务端连接配置。存在本机，不上传。
public final class CallSettings: ObservableObject {
    @Published public var baseURL: String {
        didSet { UserDefaults.standard.set(baseURL, forKey: "auris.baseURL") }
    }
    @Published public var token: String {
        didSet { UserDefaults.standard.set(token, forKey: "auris.token") }
    }

    public init() {
        baseURL = UserDefaults.standard.string(forKey: "auris.baseURL") ?? ""
        token = UserDefaults.standard.string(forKey: "auris.token") ?? ""
    }

    public var ready: Bool {
        !baseURL.trimmingCharacters(in: .whitespaces).isEmpty && !token.isEmpty
    }

    func url(_ path: String, query: [String: String] = [:]) -> URL? {
        var text = baseURL.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("/") { text.removeLast() }
        guard var comp = URLComponents(string: text + path) else { return nil }
        if !query.isEmpty {
            comp.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        return comp.url
    }

    /// http 换成 ws，https 换成 wss。
    func wsURL(_ path: String) -> URL? {
        guard let http = url(path),
              var comp = URLComponents(url: http, resolvingAgainstBaseURL: false) else { return nil }
        comp.scheme = (http.scheme == "https") ? "wss" : "ws"
        return comp.url
    }
}

/// CallKit 接入。
///
/// 来电两条路：VoIP 推送（主）和轮询（备用，推送不可用时）。
/// 通话两条流：麦克风上行 /stream，合成语音下行 /say。
public final class CallCenter: NSObject, ObservableObject, CXProviderDelegate {
    @Published public var state = "idle"
    @Published public var upstreamState = "idle"
    @Published public var downstreamState = "idle"
    @Published public var level: Float = 0
    public var settings: CallSettings?

    /// 上行：麦克风采集 + WebSocket 推送。
    public let capture = AudioCapture()
    public let upstream = AudioUpstream()

    /// 下行：文本进来，PCM 块出去。
    public let sayChannel = SayChannel()
    public let player = AudioPlayerStream()

    /// VoIP 推送。
    public let push = PushKitBridge()
    @Published public var voipToken: String = ""

    /// 服务端回来的文本（转写、垫音、情绪向量），交给上层。
    public var onServerText: ((String) -> Void)?

    private var provider: CXProvider?
    private var controller = CXCallController()
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    /// 当前正在响的那通电话的 id。推送和轮询可能撞在一起，靠它去重。
    public private(set) var callId: String?

    /// 是否在通话中。中断、切路由之后的自动重建靠它判断。
    private var inCall = false

    /// 来电显示的名字
    public var callerName: String = "砚川"

    public override init() {
        super.init()
        let conf = CXProviderConfiguration(localizedName: callerName)
        conf.supportsVideo = false
        conf.maximumCallGroups = 1
        conf.maximumCallsPerCallGroup = 1
        conf.supportedHandleTypes = [CXHandle.HandleType.generic]
        let p = CXProvider(configuration: conf)
        p.setDelegate(self, queue: nil)
        provider = p

        // 上行
        capture.onFrame = { [weak self] frame in
            self?.upstream.send(frame)
        }
        capture.onLevel = { [weak self] value in
            self?.level = value
        }
        upstream.onStateChange = { [weak self] s in
            self?.upstreamState = s.rawValue
        }
        upstream.onText = { [weak self] text in
            self?.onServerText?(text)
        }

        // 下行
        sayChannel.onAudio = { [weak self] pcm in
            self?.player.play(pcm)
        }
        sayChannel.onStateChange = { [weak self] s in
            self?.downstreamState = s.rawValue
        }

        // 推送：把服务端下发的 callId 一并带进来，跟轮询去重
        push.onIncoming = { [weak self] id in
            self?.ring(callId: id)
        }
        push.onToken = { [weak self] token in
            self?.voipToken = token
        }

        observeAudioSession()
        state = "ready"
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
    }

    // MARK: - 推送

    /// App 启动时调一次。拿到 token 交给服务端保存。
    public func registerPush() {
        push.register()
    }

    // MARK: - 轮询（备用）

    /// 推送不可用时的兼底。每 3 秒问一次服务端有没有待拨号。
    public func startPolling(interval: TimeInterval = 3) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.poll()
        }
        state = "watching"
    }

    public func stopPolling() {
        timer?.invalidate()
        timer = nil
        state = "idle"
    }

    func poll() {
        guard let cfg = settings, cfg.ready, let url = cfg.url("/check") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.setValue(cfg.token, forHTTPHeaderField: "x-vox-token")
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pending = obj["pending"] as? [String: Any],
                  let id = pending["callId"] as? String else { return }
            DispatchQueue.main.async {
                self?.ring(callId: id)
                self?.clearPending()
            }
        }.resume()
    }

    func clearPending() {
        guard let cfg = settings, cfg.ready, let url = cfg.url("/clear") else { return }
        var req = URLRequest(url: url)
        req.setValue(cfg.token, forHTTPHeaderField: "x-vox-token")
        URLSession.shared.dataTask(with: req).resume()
    }

    // MARK: - 来电

    /// 让系统弹出全屏来电界面。锁屏、勿扰、耳机、车载都能接。
    /// 同一个 callId 只弹一次：推送和轮询同时到也不会弹俩。
    public func ring(callId id: String? = nil) {
        if let id = id {
            guard callId != id else { return }
            callId = id
        }

        guard let provider = provider else { state = "no provider"; return }
        state = "pressed"

        let handle = CXHandle(type: .generic, value: callerName)
        let update = CXCallUpdate()
        update.remoteHandle = handle
        update.localizedCallerName = callerName
        update.hasVideo = false
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false

        provider.reportNewIncomingCall(with: UUID(), update: update) { [weak self] error in
            DispatchQueue.main.async {
                if let error = error {
                    self?.state = "in-fail: " + error.localizedDescription
                } else {
                    self?.state = "ringing"
                }
            }
        }
    }

    /// 从 App 内主动拨出，同样走系统通话界面。
    public func dial() {
        state = "dialing"
        let handle = CXHandle(type: .generic, value: callerName)
        let action = CXStartCallAction(call: UUID(), handle: handle)
        action.isVideo = false
        controller.request(CXTransaction(action: action)) { [weak self] error in
            DispatchQueue.main.async {
                if let error = error {
                    self?.state = "dial-fail: " + error.localizedDescription
                } else {
                    self?.state = "dial-ok"
                }
            }
        }
    }

    // MARK: - 上行采集

    /// 真正开麦。**只能从 didActivate 里调**，接听动作里直接开大概率静音。
    public func startAudio() {
        guard let cfg = settings, cfg.ready else {
            state = "no server"
            return
        }

        inCall = true

        if let ws = cfg.wsURL("/stream") {
            upstream.connect(to: ws, token: cfg.token)
        }
        if let say = cfg.wsURL("/say") {
            sayChannel.connect(to: say, token: cfg.token)
        }

        do {
            try player.start()
        } catch {
            state = "player-fail: " + error.localizedDescription
        }

        do {
            try capture.start()
            state = "listening"
        } catch {
            state = "mic-fail: " + error.localizedDescription
        }
    }

    /// 挂断就关麦，会话交回去。
    public func stopAudio() {
        inCall = false
        capture.stop()
        upstream.close()
        sayChannel.close()
        player.stop()
        level = 0
    }

    // MARK: - 音频会话变化

    private func observeAudioSession() {
        let c = NotificationCenter.default

        observers.append(c.addObserver(forName: AVAudioSession.interruptionNotification,
                                       object: nil, queue: .main) { [weak self] note in
            self?.handleInterruption(note)
        })

        observers.append(c.addObserver(forName: AVAudioSession.routeChangeNotification,
                                       object: nil, queue: .main) { [weak self] note in
            self?.handleRouteChange(note)
        })

        observers.append(c.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                       object: nil, queue: .main) { [weak self] _ in
            self?.rebuildAudio(reason: "media-services-reset")
        })
    }

    private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }

        switch type {
        case .began:
            state = "interrupted"
        case .ended:
            let optRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optRaw)
            if options.contains(.shouldResume) {
                rebuildAudio(reason: "interruption-end")
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }

        switch reason {
        case .oldDeviceUnavailable, .newDeviceAvailable, .override:
            rebuildAudio(reason: "route-change-" + String(raw))
        default:
            break
        }
    }

    /// 采集和播放要一起重建。只重建采集的话，切完耳机就变成
    /// 「你说话他听得见，他说话你听不着」。
    private func rebuildAudio(reason: String) {
        guard inCall else { return }

        capture.stop()
        player.close()

        do {
            try player.start()
        } catch {
            state = "player-fail: " + error.localizedDescription
        }

        do {
            try capture.start()
            state = "listening"
        } catch {
            state = "mic-fail: " + error.localizedDescription
        }
    }

    // MARK: - 播放

    /// 说一句。优先走流式（首块到就开声）；流式通道没连上才回退到整段合成。
    public func speak(_ text: String) {
        if sayChannel.state == .open {
            sayChannel.say(text)
            state = "speaking-stream"
            return
        }

        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .voiceChat,
                                 options: [.defaultToSpeaker, .allowBluetooth])
        try? session.setActive(true)

        guard let cfg = settings, cfg.ready, let url = cfg.url("/say", query: ["text": text]) else {
            state = "no server"
            return
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.setValue(cfg.token, forHTTPHeaderField: "x-vox-token")
        state = "speaking"

        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let data = data else { return }
            DispatchQueue.main.async {
                let audioPlayer = try? AVAudioPlayer(data: data)
                audioPlayer?.play()
                self?.state = "playing"
            }
        }.resume()
    }

    // MARK: - CXProviderDelegate

    public func providerDidReset(_ provider: CXProvider) {
        callId = nil
        stopAudio()
        state = "reset"
    }

    public func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        state = "answered"
        // 不在这里开麦：音频通道要等 didActivate 才交出来
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        state = "ended"
        callId = nil
        player.stop()
        stopAudio()
        action.fulfill()
    }

    public func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        state = "started"
        action.fulfill()
    }

    /// 系统把音频通道交出来，这时候才能开引擎。
    public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        startAudio()
    }

    /// 通话被系统收回（插电话、Siri、媒体重置），把链路收干净。
    public func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        stopAudio()
    }
}
