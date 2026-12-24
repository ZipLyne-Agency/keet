import AVFoundation
import CoreAudio
import KeetCore
import os

private let log = Logger(subsystem: "agency.ziplyne.keet", category: "chime")

/// Quick re-presses (a bouncing key switch, a false start) get one chime, not a burst.
struct CueGate {
    static let quiet: Duration = .milliseconds(1500)
    private var last: ContinuousClock.Instant?

    mutating func played(at now: ContinuousClock.Instant) { last = now }

    /// True when a chime played moments ago. Counts from the last chime heard, so skipped
    /// or cancelled presses can't keep a later dictation silent.
    func suppresses(at now: ContinuousClock.Instant) -> Bool {
        guard let last else { return false }
        return last.duration(to: now) < Self.quiet
    }
}

/// One cue per hold. Waking a display's speakers can block for hundreds of
/// milliseconds. Neither the keyboard run loop nor microphone work waits on it.
final class StartSound: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "keet.chime", qos: .userInitiated)
    /// Owned by queue.
    nonisolated(unsafe) private static var gate = CueGate()
    private let lock = NSLock()
    private var cancelled = false
    private var isCancelled: Bool { lock.withLock { cancelled } }
    // Owned by queue. Only keep the output device running for this cue.
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?

    func prepare(volume: Float = 0.35) {
        Self.queue.async { [self] in
            guard !isCancelled else { return }
            if Self.gate.suppresses(at: .now) {
                log.notice("chime skipped: one just played")
                return
            }
            do {
                try AudioRecorder.guarded {
                    let output = AVAudioEngine()
                    let node = AVAudioPlayerNode()
                    engine = output
                    player = node
                    node.volume = volume
                    output.attach(node)
                    output.connect(node, to: output.mainMixerNode, format: Self.chime.format)
                    Self.useLargerBuffer(output)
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
                Self.gate.played(at: .now)
                completion(true)
                Self.queue.asyncAfter(deadline: .now() + 0.25) { [self] in stopOutput() }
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

    /// The default 512 frames give each cycle 11 ms, and on an overloaded Mac Keet missed
    /// one as a chime started. A chime can afford twice that.
    private static func useLargerBuffer(_ output: AVAudioEngine) {
        guard let unit = output.outputNode.audioUnit else { return }
        var frames: UInt32 = 1024
        let status = AudioUnitSetProperty(unit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0,
                                          &frames, UInt32(MemoryLayout<UInt32>.size))
        if status != noErr { log.error("chime buffer size refused (\(status))") }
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
