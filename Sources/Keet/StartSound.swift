import AVFoundation
import KeetCore

/// One cue per hold. Waking a display's speakers can block for hundreds of
/// milliseconds. Neither the keyboard run loop nor microphone work waits on it.
final class StartSound: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "keet.chime", qos: .userInitiated)
    private let lock = NSLock()
    private var cancelled = false
    private var isCancelled: Bool { lock.withLock { cancelled } }
    // Owned by queue. Only keep the output device running for this cue.
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?

    func prepare(volume: Float = 0.35) {
        Self.queue.async { [self] in
            guard !isCancelled else { return }
            do {
                try AudioRecorder.guarded {
                    let output = AVAudioEngine()
                    let node = AVAudioPlayerNode()
                    engine = output
                    player = node
                    node.volume = volume
                    output.attach(node)
                    output.connect(node, to: output.mainMixerNode, format: Self.chime.format)
                    try output.start()
                }
            } catch {
                stopOutput()
            }
        }
    }

    /// Called only after the minimum hold. Check again after output startup in
    /// case the user released the key or typed an Option shortcut meanwhile.
    func play(then completion: @escaping @Sendable (Bool) -> Void) {
        Self.queue.async { [self] in
            guard !isCancelled, let player, engine?.isRunning == true else {
                stopOutput()
                completion(false)
                return
            }
            do {
                try AudioRecorder.guarded {
                    player.scheduleBuffer(Self.chime)
                    player.play()
                }
                completion(true)
                Self.queue.asyncAfter(deadline: .now() + 0.2) { [self] in stopOutput() }
            } catch {
                stopOutput()
                completion(false)
            }
        }
    }

    func cancel() {
        lock.withLock { cancelled = true }
        Self.queue.async { [self] in stopOutput() }
    }

    private func stopOutput() {
        if let engine { try? AudioRecorder.guarded { engine.stop() } }
        player = nil
        engine = nil
    }

    private static let chime: AVAudioPCMBuffer = {
        let rate = 44_100
        var samples: [Float] = []
        // D6 then G6, each with a 4 ms attack and a quick exponential fade.
        for (frequency, duration) in [(1174.66, 0.045), (1567.98, 0.06)] {
            let count = Int(Double(rate) * duration)
            for i in 0..<count {
                let t = Double(i) / Double(rate)
                let envelope = min(1, t / 0.004) * exp(-t / (duration / 3.2))
                samples.append(Float(sin(2 * .pi * frequency * t) * envelope * 0.8))
            }
        }
        let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].update(from: samples, count: samples.count)
        return buffer
    }()
}
