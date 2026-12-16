import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import KeetObjC
import Synchronization

/// Single-producer sample store. The real-time audio thread appends; any other
/// thread reads up to the published count. No locks or allocation on the audio thread.
final class SampleStore: @unchecked Sendable {
    let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private let written = Atomic<Int>(0)
    // Device notifications can arrive after a rebuild. Invalidate only the
    // original store and let the recording queue decide how to finish.
    private let invalidated = Atomic<Bool>(false)
    var interrupted: Bool { invalidated.load(ordering: .acquiring) }
    func interrupt() { invalidated.store(true, ordering: .releasing) }

    init(capacity: Int) {
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
    }

    deinit { storage.deallocate() }

    /// Frames the hardware delivered that never reached us (gaps in sample time).
    private let dropped = Atomic<Int>(0)
    /// Next expected sample time. Audio thread only, apart from `reset()`.
    private var expectedSampleTime = -1.0

    /// Only call while the producer is stopped.
    func reset() {
        written.store(0, ordering: .releasing)
        dropped.store(0, ordering: .relaxed)
        expectedSampleTime = -1
    }

    /// Audio thread: notes a gap between this buffer and the previous one.
    func noteSampleTime(_ sampleTime: Double, frames: Int) {
        if expectedSampleTime >= 0, sampleTime > expectedSampleTime + 1 {
            dropped.add(Int(sampleTime - expectedSampleTime), ordering: .relaxed)
        }
        expectedSampleTime = sampleTime + Double(frames)
    }

    var droppedFrames: Int { dropped.load(ordering: .relaxed) }

    /// Audio thread. `stride` is the channel count of an interleaved buffer; channel 0 is kept.
    func append(_ source: UnsafePointer<Float>, frames: Int, stride: Int) {
        let start = written.load(ordering: .relaxed)
        let n = min(frames, capacity - start)
        guard n > 0 else { return }
        if stride == 1 {
            (storage + start).update(from: source, count: n)
        } else {
            for i in 0..<n { storage[start + i] = source[i * stride] }
        }
        written.store(start + n, ordering: .releasing)
    }

    var count: Int { written.load(ordering: .acquiring) }

    func copy(from start: Int, to end: Int) -> [Float] {
        guard start >= 0, end > start, end <= count else { return [] }
        return Array(UnsafeBufferPointer(start: storage + start, count: end - start))
    }
}

/// Captures mono audio directly or through an `AVAudioSinkNode`. Both receive each
/// hardware IO cycle (about 10 ms) directly. An input tap would hand audio over in
/// 100 ms or larger blocks, and whatever sits in a half-filled block at stop is lost:
/// that is exactly where the last word of a sentence lives.
public final class AudioRecorder: @unchecked Sendable {
    public enum RecorderError: LocalizedError {
        case noInputDevice
        case unreadableFixture
        /// AVAudioEngine raised an exception, usually because the microphone's format
        /// changed while the graph was being built (devices coming and going as a
        /// simulator boots or a dock reconnects). Building again on the next try works.
        case engine(String)
        public var errorDescription: String? {
            switch self {
            case .unreadableFixture: "The test audio file could not be read."
            case .noInputDevice: "No microphone is available."
            case .engine(let reason): "The audio engine refused the microphone: \(reason)"
            }
        }
    }

    /// Runs AVAudioEngine work and turns an Objective-C exception into a Swift error.
    /// Without this, an exception from `connect` or `start` ends the whole app, and the
    /// dictation key stops working until Keet is opened again.
    public static func guarded<T>(_ body: () throws -> T) throws -> T {
        var result: Result<T, Error>?
        if let exception = KTCatchException({ result = Result { try body() } }) {
            throw RecorderError.engine(exception.localizedDescription)
        }
        return try result!.get()
    }

    /// Longest recording, in seconds. Memory is only used as audio arrives
    /// (about 11 MB a minute at 48 kHz).
    public static let maximumSeconds = 1800.0

    public private(set) var sampleRate: Double = 48_000
    public private(set) var isRunning = false
    /// Successful graph builds, for the headless lifecycle regression probe.
    public private(set) var engineBuildCount = 0

    public var interrupted: Bool { store?.interrupted == true }

    /// The microphone to record from, by CoreAudio UID. nil follows the system default.
    /// A device that has gone away also falls back to the system default.
    public var preferredDeviceUID: String? {
        didSet {
            if preferredDeviceUID != oldValue {
                needsRebuild = true
                preferEngine = false
            }
        }
    }

    /// Name of the device the engine is actually built on.
    public private(set) var activeDeviceName: String?
    private var activeTransport: InputDevice.Transport?

    /// How long after `start()` the first audio should have arrived. With the engine
    /// prepared ahead, USB and built-in microphones deliver it in 23 to 69 ms; an
    /// engine built at that moment takes about 400 ms (measured with `keet-bench
    /// recover`). A Bluetooth headset first switches to its call profile, which takes
    /// longer still.
    public var firstAudioTimeout: Double { activeTransport == .bluetooth ? 2.0 : 0.8 }

    /// Test hook: the next engine built drops every buffer, like one built on a device
    /// that re-enumerated under it. Used by `keet-bench recover`.
    public static var dropAudioOnNextBuild = false

    /// macOS voice processing on the input: noise suppression, automatic gain, and echo
    /// cancellation (so sound from the Mac's own speakers is removed from the recording).
    public var voiceProcessing = false {
        didSet { if voiceProcessing != oldValue { needsRebuild = true } }
    }

    private var direct: DeviceCapture?
    private var preferEngine = false
    public var usesDeviceCapture: Bool { direct != nil }
    private var engine: AVAudioEngine?
    private var store: SampleStore?
    private var needsRebuild = true
    private var builtHardwareFormat: AVAudioFormat?
    private var configObserver: NSObjectProtocol?

    // Test injection: feed a file in real time instead of the microphone.
    private let testSamples: [Float]?
    private let injecting: Bool
    private var testTimer: DispatchSourceTimer?
    private let testQueue = DispatchQueue(label: "keet.recorder.test")

    public init(testAudioFile: URL? = nil) {
        injecting = testAudioFile != nil
        if let url = testAudioFile, let loaded = try? Self.loadMono(url), !loaded.samples.isEmpty {
            testSamples = loaded.samples
            sampleRate = loaded.rate
        } else {
            testSamples = nil
        }
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
    }

    /// Forces the next `prepare()` to rebuild, e.g. after the system default input changed.
    public func invalidate() {
        needsRebuild = true
        preferEngine = false
    }

    /// Builds the engine ahead of the first key press so starting is only `start()`.
    public func prepare() throws {
        if injecting, testSamples == nil { throw RecorderError.unreadableFixture }
        guard !injecting, needsRebuild || interrupted else { return }
        guard !isRunning else { return }
        let active = preferredDeviceUID.flatMap(AudioDevices.device(uid:)) ?? AudioDevices.defaultInput()
        if !voiceProcessing, !preferEngine, let active,
           let capture = DeviceCapture(active, dropAudio: Self.dropAudioOnNextBuild) {
            Self.dropAudioOnNextBuild = false
            if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
            configObserver = nil
            engine = nil
            direct = capture
            sampleRate = capture.sampleRate
            store = capture.store
            activeDeviceName = active.name
            activeTransport = active.transport
            needsRebuild = false
            engineBuildCount += 1
            return
        }
        direct = nil
        try buildEngine()
    }

    /// Only the AVAudioEngine calls that can raise are guarded: an exception skips the
    /// cleanup of every Swift frame it passes through, so this frame stays outside.
    private func buildEngine() throws {
        let (engine, input) = try Self.guarded { () -> (AVAudioEngine, AVAudioInputNode) in
            let engine = AVAudioEngine()
            return (engine, engine.inputNode)
        }
        let chosen = preferredDeviceUID.flatMap(AudioDevices.device(uid:))
        if let chosen, let unit = input.audioUnit {
            var id = chosen.id
            AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                &id, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        let active = chosen ?? AudioDevices.defaultInput()
        activeDeviceName = active?.name
        activeTransport = active?.transport
        if voiceProcessing {
            try Self.guarded {
                try input.setVoiceProcessingEnabled(true)
                // Keep other apps' audio at full volume while dictating.
                input.voiceProcessingOtherAudioDuckingConfiguration =
                    AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
            }
        }
        let format = try Self.guarded { input.outputFormat(forBus: 0) }
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInputDevice }

        let store = SampleStore(capacity: Int(format.sampleRate * Self.maximumSeconds))
        let deaf = Self.dropAudioOnNextBuild
        Self.dropAudioOnNextBuild = false
        let sink = AVAudioSinkNode { timestamp, frameCount, bufferList in
            if deaf { return noErr }
            if timestamp.pointee.mFlags.contains(.sampleTimeValid) {
                store.noteSampleTime(timestamp.pointee.mSampleTime, frames: Int(frameCount))
            }
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
            guard let first = buffers.first, let data = first.mData else { return noErr }
            store.append(
                data.assumingMemoryBound(to: Float.self),
                frames: Int(frameCount),
                stride: max(1, Int(first.mNumberChannels))
            )
            return noErr
        }
        try Self.guarded {
            engine.attach(sink)
            engine.connect(input, to: sink, format: format)
            engine.prepare()
        }

        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak engine] _ in
            // Choosing a specific microphone makes the engine post this about 145 ms
            // after it starts, while it keeps running and capturing normally. Only a
            // change that actually stopped the engine (a mic unplugged mid-dictation)
            // needs handling.
            guard engine?.isRunning != true else { return }
            store.interrupt()
        }

        self.engine = engine
        self.store = store
        self.sampleRate = format.sampleRate
        // Hardware input and graph output need not have the same channel count.
        // Comparing a mono microphone with the graph's stereo output rebuilt a
        // healthy engine on every press and delayed capture unnecessarily.
        builtHardwareFormat = try? Self.guarded { input.inputFormat(forBus: 0) }
        needsRebuild = false
        engineBuildCount += 1
    }

    public func start() throws {
        guard !isRunning else { return }
        if let testSamples {
            startInjecting(testSamples)
            isRunning = true
            return
        }
        try prepare()
        if let direct {
            if direct.start() {
                isRunning = true
                return
            }
            preferEngine = direct.formatIsCurrent
            needsRebuild = true
            self.direct = nil
            try buildEngine()
        }
        // The device's format can change while idle (another app switched its sample
        // rate, or the device re-enumerated after sleep). An engine built for the old
        // format gets no audio. Compare the hardware side: once the sink is connected,
        // the input node's output format just reports the connection's format.
        if let engine, let builtHardwareFormat {
            let hardware = try? Self.guarded { engine.inputNode.inputFormat(forBus: 0) }
            if hardware?.sampleRate != builtHardwareFormat.sampleRate
                || hardware?.channelCount != builtHardwareFormat.channelCount {
                needsRebuild = true
                try buildEngine()
            }
        }
        store?.reset()
        do {
            try Self.guarded { try engine?.start() }
        } catch {
            // A stale engine (device unplugged, sample rate changed) fails here; rebuild once.
            needsRebuild = true
            try buildEngine()
            store?.reset()
            do { try Self.guarded { try engine?.start() } }
            catch { needsRebuild = true; throw error }
        }
        isRunning = true
    }

    /// Throws away the running engine, builds a fresh one on the devices as they are
    /// now, and starts it. For a started engine that delivers no audio: after sleep,
    /// a USB dock can re-enumerate its devices while the engine is being built, and
    /// the engine ends up connected with a format the device no longer has.
    /// Anything captured so far is discarded.
    public func rebuildAndRestart() throws {
        if let direct {
            direct.stop()
            preferEngine = true
        }
        try? Self.guarded { engine?.stop() }
        isRunning = false
        needsRebuild = true
        try start()
    }

    /// Stops capture and returns everything recorded, at `sampleRate`.
    @discardableResult
    public func stop() -> [Float] {
        guard isRunning else { return [] }
        if testSamples != nil {
            testTimer?.cancel()
            testQueue.sync {}
            testTimer = nil
        } else if let direct {
            direct.stop()
        } else {
            try? Self.guarded { engine?.stop() }
            if (try? Self.guarded { engine?.prepare() }) == nil { needsRebuild = true }
        }
        isRunning = false
        guard let store else { return [] }
        let samples = store.copy(from: 0, to: store.count)
        store.reset()
        return samples
    }

    public var capturedCount: Int { store?.count ?? 0 }

    /// Audio the hardware captured but that never reached Keet during the current or
    /// last recording, in milliseconds: dropouts, usually from an overloaded Mac.
    public var droppedMs: Int {
        guard let store, sampleRate > 0 else { return 0 }
        return Int(Double(store.droppedFrames) / sampleRate * 1000)
    }

    /// Within a second of the maximum length; the caller should finish up.
    public var isNearlyFull: Bool {
        guard let store else { return false }
        return store.count >= store.capacity - Int(sampleRate)
    }

    /// Whether the underlying engine is actually running (it can stop on its own
    /// when the hardware configuration changes).
    public var engineIsRunning: Bool { direct?.running ?? engine?.isRunning ?? false }

    public func samples(from start: Int, to end: Int) -> [Float] {
        store?.copy(from: start, to: end) ?? []
    }

    // MARK: - Test injection

    private func startInjecting(_ source: [Float]) {
        let store = SampleStore(capacity: Int(sampleRate * Self.maximumSeconds))
        self.store = store
        let chunk = Int(sampleRate / 100)
        var position = 0
        let timer = DispatchSource.makeTimerSource(queue: testQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
        timer.setEventHandler {
            var block = [Float](repeating: 0, count: chunk)
            for i in 0..<chunk {
                block[i] = position + i < source.count
                    ? source[position + i]
                    : Float.random(in: -2e-4...2e-4)  // room tone after the clip ends
            }
            position += chunk
            block.withUnsafeBufferPointer { store.append($0.baseAddress!, frames: chunk, stride: 1) }
        }
        testTimer = timer
        timer.resume()
    }

    public static func loadMono(_ url: URL) throws -> (samples: [Float], rate: Double) {
        let file = try AVAudioFile(forReading: url)
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: file.processingFormat.sampleRate,
            channels: 1, interleaved: false)!
        let frames = AVAudioFrameCount(file.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
            return ([], format.sampleRate)
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0] else { return ([], format.sampleRate) }
        return (Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))), format.sampleRate)
    }
}
