import Foundation
import AVFoundation

/// 麦克风采集。把通话里的输入音频转成 16kHz / 单声道 / Int16 PCM 帧，交给上行通道。
///
/// CallKit 环境下的采集有三处必须处理，否则会永久静音：
///   1. 通话中来了真电话 / 切后台 → AVAudioSession 中断，tap 直接死。要接 interruption 通知，恢复时重建。
///   2. 切换音频路由（插耳机、接蓝牙）→ engine 配置变化。要接 routeChange 和配置变化通知。
///   3. 全双工下的自听与回授 → 开 voice processing（AEC），否则 AI 说话时上行会卡。
public final class AudioCapture {

    public struct Frame {
        public let pcm: Data
        public let capturedAt: Date
    }

    public enum CaptureError: Error {
        case formatUnavailable
        case converterFailed
        case engineStartFailed(String)
    }

    /// 每帧时长。0.32s = 5120 采样点 = 10240 字节。
    public var frameDuration: TimeInterval = 0.32

    /// 出帧回调。在音频线程上调用，不要在回调里做重活。
    public var onFrame: ((Frame) -> Void)?
    /// 音量回调，0...1，给界面画波形用。主线程。
    public var onLevel: ((Float) -> Void)?
    /// 采集是否在跑（中断时会变 false，恢复后变 true）。
    public var onStateChange: ((Bool) -> Void)?

    public private(set) var isRunning = false

    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var pending = Data()
    private var observers: [NSObjectProtocol] = []
    private var rebuilding = false

    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                             sampleRate: 16_000,
                                             channels: 1,
                                             interleaved: true)!

    public init() {}

    // MARK: - 开关

    public func start() throws {
        guard !isRunning else { return }
        try activateSession()
        observeSystemEvents()
        try attachAndRun()
        isRunning = true
    }

    public func stop() {
        guard isRunning else { return }
        removeObservers()
        stopEngine()
        try? AVAudioSession.sharedInstance().setActive(false,
                                                    options: [.notifyOthersOnDeactivation])
        isRunning = false
    }

    // MARK: - 会话与引擎

    private func activateSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord,
                                mode: .voiceChat,
                                options: [.defaultToSpeaker, .allowBluetooth])
        try session.setActive(true)
    }

    private func attachAndRun() throws {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CaptureError.formatUnavailable
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw CaptureError.converterFailed
        }
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        self.converter = converter

        // 回声消除。开不了就退回 session 的 voiceChat 模式，不阻断采集。
        do {
            try input.setVoiceProcessingEnabled(true)
        } catch {
            // 模拟器、部分旧设备不支持，忽略
        }

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.handle(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw CaptureError.engineStartFailed(error.localizedDescription)
        }
    }

    private func stopEngine() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        converter = nil
        pending.removeAll()
    }

    // MARK: - 系统事件：中断、路由变化、引擎配置变化

    private func observeSystemEvents() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                           object: session,
                                           queue: .main) { [weak self] note in
            self?.handleInterruption(note)
        })

        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                           object: session,
                                           queue: .main) { [weak self] note in
            self?.handleRouteChange(note)
        })

        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange,
                                           object: engine,
                                           queue: .main) { [weak self] _ in
            self?.scheduleRebuild()
        })
    }

    private func removeObservers() {
        let center = NotificationCenter.default
        for token in observers { center.removeObserver(token) }
        observers.removeAll()
    }

    private func handleInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }

        switch type {
        case .began:
            // 系统把音频抢走了（来电、闹钟、其它 App）。tap 已经死，先停。
            stopEngine()
            onStateChange?(false)

        case .ended:
            let rawOptions = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
            guard options.contains(.shouldResume) else { return }
            scheduleRebuild()

        @unknown default:
            break
        }
    }

    private func handleRouteChange(_ note: Notification) {
        guard let info = note.userInfo,
              let raw = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }

        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .override, .routeConfigurationChange:
            scheduleRebuild()
        default:
            break
        }
    }

    /// 重建：停引擎、重开会话、重装 tap。短时间内多次触发只跑一次。
    private func scheduleRebuild() {
        guard isRunning, !rebuilding else { return }
        rebuilding = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self = self else { return }
            defer { self.rebuilding = false }
            guard self.isRunning else { return }

            self.stopEngine()
            do {
                try self.activateSession()
                try self.attachAndRun()
                self.onStateChange?(true)
            } catch {
                self.onStateChange?(false)
            }
        }
    }

    // MARK: - 转换与切帧

    private func handle(_ buffer: AVAudioPCMBuffer) {
        guard let converter = converter else { return }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat,
                                         frameCapacity: capacity) else { return }

        var supplied = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        if error != nil { return }

        let count = Int(out.frameLength)
        guard count > 0, let samples = out.int16ChannelData?[0] else { return }

        pending.append(Data(bytes: samples, count: count * MemoryLayout<Int16>.size))

        var peak: Int16 = 0
        for i in 0..<count {
            let v = samples[i] == Int16.min ? Int16.max : abs(samples[i])
            if v > peak { peak = v }
        }
        if let level = onLevel {
            let normalized = min(1, Float(peak) / 32768 * 4)
            DispatchQueue.main.async { level(normalized) }
        }

        flushIfNeeded()
    }

    private func flushIfNeeded() {
        let frameBytes = Int(targetFormat.sampleRate * frameDuration) * MemoryLayout<Int16>.size
        guard frameBytes > 0 else { return }
        while pending.count >= frameBytes {
            let chunk = pending.prefix(frameBytes)
            pending.removeFirst(frameBytes)
            onFrame?(Frame(pcm: Data(chunk), capturedAt: Date()))
        }
    }
}
