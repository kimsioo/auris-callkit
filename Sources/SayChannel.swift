import Foundation

/// 下行语音通道。发一句文本，服务端边合成边推 PCM，直接交给播放器。
///
/// 协议：
///   客户端 → {"type":"say","text":"..."}
///   服务端 → 文本帧 {"type":"begin"} / {"type":"end","firstChunkMs":..} / {"type":"error"}
///          二进制帧 = PCM 块（24kHz / 单声道 / 16bit）
public final class SayChannel {

    public enum State: String {
        case idle, connecting, open, closed
    }

    public private(set) var state: State = .idle {
        didSet {
            let current = state
            DispatchQueue.main.async { [weak self] in self?.onStateChange?(current) }
        }
    }

    /// PCM 块。主线程回调，直接丢给播放器就行。
    public var onAudio: ((Data) -> Void)?
    /// 控制消息（begin / end / error），主线程。
    public var onMeta: (([String: Any]) -> Void)?
    public var onStateChange: ((State) -> Void)?

    private var task: URLSessionWebSocketTask?
    private var endpoint: URL?
    private var token = ""

    public init() {}

    public func connect(to url: URL, token: String) {
        close()
        endpoint = url
        self.token = token

        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.setValue(token, forHTTPHeaderField: "x-vox-token")

        let t = URLSession.shared.webSocketTask(with: req)
        task = t
        state = .connecting
        t.resume()

        t.sendPing { [weak self] error in
            guard let self = self else { return }
            if error == nil {
                self.state = .open
                self.listen()
            } else {
                self.state = .closed
            }
        }
    }

    /// 发一句要念的话。没连上就直接丢，不排队。
    public func say(_ text: String) {
        guard state == .open, let task = task else { return }
        let payload: [String: Any] = ["type": "say", "text": text]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        task.send(.string(json)) { _ in }
    }

    public func close() {
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        state = .closed
    }

    // MARK: - 收

    private func listen() {
        task?.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure:
                self.state = .closed

            case .success(let message):
                switch message {
                case .data(let pcm):
                    DispatchQueue.main.async { self.onAudio?(pcm) }

                case .string(let text):
                    if let data = text.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        DispatchQueue.main.async { self.onMeta?(obj) }
                    }

                @unknown default:
                    break
                }
                self.listen()
            }
        }
    }
}
