import Foundation
import AVFoundation

/// 麦克风采集。把通话里的输入音频转成 16kHz / 单声道 / Int16 PCM 帧，交给上行通道。
/// 只在通话音频会话内运行，挂断即停。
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

    public private(set) var isRunning = false

    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var pending = Data()

    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                             sampleRate: 16_000,
                                             channels: 1,
                                             interleaved: true)!

    public init() {}

    // MARK: - 开关

    public func start() throws {
        guard !isRunning else { return }

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord,
                                mode: .voiceChat,
                                options: [.defaultToSpeaker, .allowBluetooth])
        try session.setActive(true)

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

        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.handle(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            converter = nil
            throw CaptureError.engineStartFailed(error.localizedDescription)
        }
        isRunning = true
    }

    public func stop() {
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        converter = nil
        pending.removeAll()
        isRunning = false
        try? AVAudioSession.sharedInstance().setActive(false,
                                                    options: [.notifyOthersOnDeactivation])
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
