import Foundation
import AVFoundation

/// 下行语音播放。收一块播一块，不等整句合成完。
///
/// 服务端 /say 推下来的就是 PCM，不用解码：24kHz / 单声道 / 16bit。
/// 中途可以随时 stop()，正在排队的块一起丢掉。
public final class AudioPlayerStream {

    public enum PlayerError: Error {
        case formatFailed
        case engineStartFailed(String)
    }

    /// 服务端推下来的采样率，跟 /say 保持一致。
    public var sampleRate: Double = 24000

    public private(set) var isPlaying = false

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    private var attached = false

    public init() {}

    public func start() throws {
        guard !isPlaying else { return }

        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                      sampleRate: sampleRate,
                                      channels: 1,
                                      interleaved: true) else {
            throw PlayerError.formatFailed
        }
        format = fmt

        if !attached {
            engine.attach(player)
            attached = true
        }
        engine.connect(player, to: engine.mainMixerNode, format: fmt)
        engine.prepare()

        do {
            try engine.start()
        } catch {
            throw PlayerError.engineStartFailed(error.localizedDescription)
        }

        player.play()
        isPlaying = true
    }

    /// 排一块 PCM 进去。块太小也没关系，会接着上一块播。
    public func play(_ pcm: Data) {
        guard isPlaying, let fmt = format else { return }
        let frames = AVAudioFrameCount(pcm.count / MemoryLayout<Int16>.size)
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return }

        buffer.frameLength = frames
        pcm.withUnsafeBytes { raw in
            guard let src = raw.bindMemory(to: Int16.self).baseAddress,
                  let dst = buffer.int16ChannelData?[0] else { return }
            dst.update(from: src, count: Int(frames))
        }

        player.scheduleBuffer(buffer, completionHandler: nil)
    }

    /// 打断：立刻静音，排队中的块全部丢弃。
    public func stop() {
        guard isPlaying else { return }
        player.stop()
        player.reset()
        engine.stop()
        isPlaying = false
    }

    public func close() {
        stop()
        if attached {
            engine.detach(player)
            attached = false
        }
        format = nil
    }
}
