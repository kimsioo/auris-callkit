import Foundation

/// 上行音频通道。把采集帧按二进制发到服务端 /stream，接收服务端回来的文本。
/// 音频有时效，断线只重连通道，不补帧。
public final class AudioUpstream {

    public enum State: String {
        case idle, connecting, open, closed
    }

    public private(set) var state: State = .idle {
        didSet {
            let current = state
            DispatchQueue.main.async { [weak self] in self?.onStateChange?(current) }
        }
    }

    /// 服务端回来的文本（转写、垫音、情绪向量），主线程回调。
    public var onText: ((String) -> Void)?
    public var onStateChange: ((State) -> Void)?

    private var task: URLSessionWebSocketTask?
    private var endpoint: URL?
    private var token = ""
    private var retry = 0
    private var closedByUser = false

    public init() {}

    public func connect(to url: URL, token: String) {
        closedByUser = false
        endpoint = url
        self.token = token
        retry = 0
        open()
    }

    public func send(_ frame: AudioCapture.Frame) {
        guard state == .open, let task = task else { return }
        task.send(.data(frame.pcm)) { [weak self] error in
            if error != nil { self?.handleDrop() }
        }
    }

    public func close() {
        closedByUser = true
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        state = .closed
    }

    // MARK: - 内部

    private func open() {
        guard let url = endpoint else { return }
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
                self.retry = 0
                self.state = .open
                self.listen()
            } else {
                self.handleDrop()
            }
        }
    }

    private func listen() {
        task?.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure:
                self.handleDrop()
            case .success(let message):
                var text: String?
                switch message {
                case .string(let s):
                    text = s
                case .data(let d):
                    text = String(data: d, encoding: .utf8)
                @unknown default:
                    text = nil
                }
                if let text = text {
                    DispatchQueue.main.async { self.onText?(text) }
                }
                self.listen()
            }
        }
    }

    private func handleDrop() {
        guard !closedByUser else { return }
        task?.cancel(with: .abnormalClosure, reason: nil)
        task = nil
        state = .closed
        guard retry < 3 else { return }
        retry += 1
        let delay = pow(2.0, Double(retry)) * 0.5
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.open()
        }
    }
}
