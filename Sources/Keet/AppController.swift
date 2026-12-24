import AVFoundation
import AppKit
import KeetCore
import os

private let log = Logger(subsystem: "agency.ziplyne.keet", category: "dictation")

/// Owns dictation from key press to inserted text, plus the state the window shows.
///
/// Threading: the recorder and everything that reads audio live on `audioQueue`;
/// UI, hotkey and insertion live on the main thread.
@MainActor
final class AppController: ObservableObject {
    enum ModelState: Equatable {
        case loading
        case ready(loadMs: Int)
        case failed(String)

        var isReady: Bool { if case .ready = self { return true } else { return false } }
    }

    enum Phase: Equatable { case idle, listening, transcribing }

    enum DictionaryState: Equatable {
        case empty
        /// Loading, or downloading the word-spotting model the first time.
        case preparing(firstTime: Bool)
        case active(words: Int)
        case failed(String)
    }

    enum HebrewState: Equatable {
        /// No Hebrew key is set, so the model isn't loaded.
        case off
        /// The first time a key is set: 1.6 GB, fraction done.
        case downloading(Double)
        case loading
        case ready(loadMs: Int)
        case failed(String)

        var isReady: Bool { if case .ready = self { return true } else { return false } }
    }

    @Published private(set) var modelState: ModelState = .loading
    /// The function key held for Hebrew; nil when Hebrew is off.
    @Published private(set) var hebrewKey: FunctionKey?
    @Published private(set) var hebrewState: HebrewState = .off
    /// macOS refused the Hebrew key because another app already registered it.
    @Published private(set) var hebrewKeyTaken = false
    let functionHotkey = FunctionKeyHotkey()
    private let hebrew = HebrewTranscriber()
    private var hebrewTask: Task<Void, Never>?
    private var englishTask: Task<Void, Never>?
    private var hebrewVerified = false
    /// Keeps the Hebrew model from being swapped out between dictations.
    private var hebrewKeepAlive: Timer?
    /// Bumped whenever Hebrew is switched, so a stale download or load can't report in.
    private var hebrewGeneration = 0
    /// The key being held right now. While one dictation key is down the other is ignored.
    private var heldLanguage: DictationLanguage?
    @Published private(set) var dictionaryState: DictionaryState = .empty
    private var dictionaryTask: Task<Void, Never>?
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var hotkeyChoice: HotkeyChoice
    @Published private(set) var inputDevices: [InputDevice] = []
    @Published private(set) var systemDefaultMic: InputDevice?
    /// nil follows the system default input.
    @Published private(set) var selectedMicUID: String?
    @Published private(set) var isTestingMic = false
    /// The app you were in before switching to Keet; history's "Paste into" targets it.
    @Published private(set) var lastExternalApp: NSRunningApplication?
    /// Play a chime when a hold becomes a dictation.
    @Published var startSoundOn: Bool = UserDefaults.standard.object(forKey: "startSound") as? Bool ?? true {
        didSet { UserDefaults.standard.set(startSoundOn, forKey: "startSound") }
    }
    /// Only the meters observe these frequent updates, never the transcript feed.
    let audioLevels = AudioLevels()
    /// macOS voice processing: noise suppression and echo cancellation on the input.
    /// On a desk microphone it cut the room noise by 17 dB in a one-off recording, but in
    /// the app's start/stop cycle the voice-processing unit failed (CoreAudio -10877) and
    /// capture stalled. Off, and not offered in Settings, until that's solved.
    @Published var noiseReduction: Bool = UserDefaults.standard.object(forKey: "noiseReduction") as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(noiseReduction, forKey: "noiseReduction")
            if isTestingMic { stopMicTest() }
            let on = noiseReduction
            audioQueue.async { [recorder] in
                recorder.voiceProcessing = on
                if !recorder.isRunning { try? recorder.prepare() }
            }
        }
    }
    /// Mute the speakers while you talk so what they play doesn't reach the mic.
    @Published var muteSpeakers: Bool = UserDefaults.standard.object(forKey: "muteSpeakers") as? Bool ?? true {
        didSet { UserDefaults.standard.set(muteSpeakers, forKey: "muteSpeakers") }
    }
    /// Tidy each dictation with Apple's on-device model before it's pasted.
    @Published var aiCleanup: Bool = UserDefaults.standard.object(forKey: "aiCleanup") as? Bool ?? true {
        didSet { UserDefaults.standard.set(aiCleanup, forKey: "aiCleanup") }
    }
    /// Whether Apple Intelligence can run the cleanup on this Mac.
    var cleanupAvailability: Cleanup.Availability { cleanup.availability }
    /// Show words in the pill while you talk.
    @Published var livePreview: Bool = UserDefaults.standard.object(forKey: "livePreview") as? Bool ?? false {
        didSet { UserDefaults.standard.set(livePreview, forKey: "livePreview") }
    }

    let history: HistoryStore
    let dictionary: DictionaryStore
    let overlay = OverlayController()
    let hotkey: HotkeyMonitor
    private let inserter: TextInserter
    /// Headless, file-backed replay through the real session and delivery queues.
    struct Replay {
        let audio: URL
        let language: DictationLanguage
        let inserter: TextInserter
    }
    private let replay: Replay?
    private let transcriber = Transcriber()
    private let cleanup = Cleanup()
    private let speakerMute = SpeakerMute()
    private let recorder: AudioRecorder
    private let audioQueue = DispatchQueue(label: "keet.audio", qos: .userInteractive)
    private let tail = TailPolicy()
    private var deviceWatcher: AudioDeviceWatcher?
    /// The pending engine rebuild after audio devices changed. A simulator booting or a
    /// dock reconnecting fires a burst of changes while formats are still settling, so
    /// only the last one in a burst rebuilds.
    private var deviceRebuild: DispatchWorkItem?
    private var activationObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    // Owned exclusively by audioQueue, like the recorder and session pumps.
    nonisolated(unsafe) private var micTestTimer: DispatchSourceTimer?
    private var liveTask: Task<Void, Never>?

    /// Holds shorter than this are treated as a stray tap of the key.
    private let minimumHold: TimeInterval = 0.16
    /// Acknowledge the press independently of the longer acceptance threshold.
    private let pillDelay: TimeInterval = 0.04

    private var session: Session?
    private let dictationWork = DictationWorkQueue()

    /// Audio-side state for the recording in progress. Touched only on `audioQueue`.
    private final class Session: @unchecked Sendable {
        let id: Int
        let language: DictationLanguage
        let pressed: CFAbsoluteTime
        let cue = StartSound()
        @MainActor var hasAudio = false
        @MainActor var pillPresented = false
        var released: CFAbsoluteTime?
        var tracker: EnergyTracker
        var readIndex = 0
        var firstAudio: CFAbsoluteTime?
        var lastAudio: CFAbsoluteTime?
        @MainActor var destination: pid_t?
        /// When the microphone started, for the no-audio watchdog.
        var captureStarted: CFAbsoluteTime?
        var captureRebuilt = false
        var pump: DispatchSourceTimer?
        var finished = false
        var lastMeterPush: CFAbsoluteTime = 0
        /// Escape on a long dictation: transcribe and keep it, but don't paste.
        @MainActor var keepOnly = false

        init(id: Int, language: DictationLanguage, sampleRate: Double, pressed: CFAbsoluteTime) {
            self.id = id
            self.language = language
            self.pressed = pressed
            tracker = EnergyTracker(sampleRate: sampleRate)
        }
    }

    private static var testing: Bool { ProcessInfo.processInfo.environment["KEET_TEST_AUDIO"] != nil }

    init(history: HistoryStore? = nil, dictionary: DictionaryStore? = nil, replay: Replay? = nil) {
        self.replay = replay
        self.inserter = replay?.inserter ?? TextInserter()
        self.history = history ?? HistoryStore()
        self.dictionary = dictionary ?? DictionaryStore()
        let testFile = ProcessInfo.processInfo.environment["KEET_TEST_AUDIO"].map { URL(fileURLWithPath: $0) }
        recorder = AudioRecorder(testAudioFile: replay?.audio ?? testFile)
        let saved = HotkeyChoice(rawValue: UserDefaults.standard.integer(forKey: "hotkey")) ?? .leftOption
        hotkeyChoice = saved
        hotkey = HotkeyMonitor(choice: saved)
        hebrewKey = FunctionKey(rawValue: UserDefaults.standard.integer(forKey: "hebrewKey"))
        if let replay { hebrewKey = replay.language == .hebrew ? .f12 : nil }
        hotkey.functionKeyCode = hebrewKey?.rawValue
        selectedMicUID = UserDefaults.standard.string(forKey: "micUID")
        recorder.preferredDeviceUID = selectedMicUID
        recorder.voiceProcessing = UserDefaults.standard.object(forKey: "noiseReduction") as? Bool ?? false

        hotkey.onPress = { [weak self] in self?.keyPressed(.english) }
        hotkey.onRelease = { [weak self] in self?.keyReleased(.english) }
        functionHotkey.onPress = { [weak self] in self?.keyPressed(.hebrew) }
        functionHotkey.onRelease = { [weak self] in self?.keyReleased(.hebrew) }
        hotkey.mayDictate = { [weak self] in self?.mayDictateHere() ?? true }
        functionHotkey.mayDictate = { [weak self] in self?.mayDictateHere() ?? true }
        hotkey.onCancel = { [weak self] reason in self?.cancel(reason) }
        hotkey.onEscape = { [weak self] in
            guard let self, self.overlay.isShowingResult else { return }
            self.overlay.hide()
        }
        hotkey.onActivity = { [weak self] in self?.userMovedOn() }
        overlay.onCopy = { [inserter] in inserter.copyTranscript($0) }

        self.dictionary.onChange = { [weak self] in self?.applyDictionary() }
        guard replay == nil else { return }
        refreshDevices()
        deviceWatcher = AudioDeviceWatcher { [weak self] in
            MainActor.assumeIsolated { self?.devicesChanged() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemWoke() }
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
            MainActor.assumeIsolated { self?.lastExternalApp = app }
        }
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        if let activationObserver { center.removeObserver(activationObserver) }
        if let wakeObserver { center.removeObserver(wakeObserver) }
    }

    func start() {
        audioQueue.async { [recorder] in try? recorder.prepare() }
        overlay.prepare()
        // A registered hot key needs no permission, so it's taken right away.
        if let key = hebrewKey { hebrewKeyTaken = !functionHotkey.register(key) }
        // UI tests can run without touching the model.
        guard ProcessInfo.processInfo.environment["KEET_SKIP_MODEL"] == nil else { return }
        // Hebrew can verify and warm its own model while English loads.
        prepareHebrew()
        loadModel()
    }

    func loadModel() {
        guard englishTask == nil else { return }
        modelState = .loading
        englishTask = Task { [weak self] in
            guard let self else { return }
            defer { self.englishTask = nil }
            await self.loadEnglish()
        }
    }

    private func loadEnglish() async {
        do {
            let t0 = CFAbsoluteTimeGetCurrent()
            try await transcriber.load()
            try await transcriber.warmUp()
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            log.notice("model ready in \(ms) ms")
            modelState = .ready(loadMs: ms)
            applyDictionary()
        } catch {
            log.error("model load failed: \(error.localizedDescription, privacy: .public)")
            modelState = .failed(error.localizedDescription)
        }
    }

    // MARK: - Dictionary

    /// Hands the current word list to the model. Called at launch and on every change;
    /// a newer call replaces one still in progress.
    func applyDictionary() {
        guard modelState.isReady else { return }
        let words = dictionary.words.map { Transcriber.VocabularyWord(text: $0.text, heardAs: $0.heardAs) }
        dictionaryTask?.cancel()
        if words.isEmpty {
            dictionaryState = .empty
        } else {
            dictionaryState = .preparing(firstTime: !Transcriber.dictionaryModelIsPresent)
        }
        dictionaryTask = Task { [weak self] in
            guard let self else { return }
            do {
                let t0 = CFAbsoluteTimeGetCurrent()
                try await self.transcriber.setVocabulary(words)
                guard !Task.isCancelled else { return }
                if !words.isEmpty { try await self.transcriber.warmDictionary() }
                try Task.checkCancellation()
                log.notice("dictionary of \(words.count) words ready in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms")
                self.dictionaryState = words.isEmpty ? .empty : .active(words: words.count)
            } catch {
                guard !Task.isCancelled else { return }
                log.error("dictionary failed: \(error.localizedDescription, privacy: .public)")
                self.dictionaryState = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: - Hebrew

    /// Downloads (the first time) and loads the Hebrew model while a Hebrew key is set.
    /// Also the retry after a failure.
    func prepareHebrew() {
        guard hebrewKey != nil, hebrewTask == nil, !hebrewState.isReady,
              ProcessInfo.processInfo.environment["KEET_SKIP_MODEL"] == nil else { return }
        hebrewGeneration += 1
        let generation = hebrewGeneration
        hebrewTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.hebrewGeneration == generation { self.hebrewTask = nil } }
            do {
                self.hebrewVerified = false
                self.hebrewState = .loading
                let checked = CFAbsoluteTimeGetCurrent()
                let verified = await Task.detached(priority: .utility) { HebrewTranscriber.verifyModel() }.value
                log.notice("hebrew model check: \(verified ? "ok" : "missing", privacy: .public) in \(Int((CFAbsoluteTimeGetCurrent() - checked) * 1000)) ms")
                guard self.hebrewGeneration == generation else { return }
                if !verified {
                    self.hebrewState = .downloading(0)
                    log.notice("downloading the hebrew model")
                    try await self.hebrew.download { [weak self] fraction in
                        Task { @MainActor in
                            guard let self, self.hebrewGeneration == generation else { return }
                            self.hebrewState = .downloading(fraction)
                        }
                    }
                }
                guard self.hebrewGeneration == generation else { return }
                self.hebrewVerified = true
                self.hebrewState = .loading
                let t0 = CFAbsoluteTimeGetCurrent()
                try await self.hebrew.load()
                try await self.hebrew.warmUp()
                guard self.hebrewGeneration == generation else { return }
                let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                log.notice("hebrew model ready in \(ms) ms")
                self.hebrewState = .ready(loadMs: ms)
                self.startHebrewKeepAlive()
            } catch {
                guard self.hebrewGeneration == generation else { return }
                log.error("hebrew model failed: \(error.localizedDescription, privacy: .public)")
                self.hebrewState = .failed(error.localizedDescription)
            }
        }
    }

    /// Hebrew can go unused for a day. A short run every ten minutes costs a fraction of a
    /// second of GPU time and keeps the model in memory.
    private func startHebrewKeepAlive() {
        hebrewKeepAlive?.invalidate()
        let timer = Timer(timeInterval: 600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.keepHebrewInMemory(ifIdleFor: .seconds(300)) }
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        hebrewKeepAlive = timer
    }

    private func keepHebrewInMemory(ifIdleFor idle: Duration) {
        guard hebrewState.isReady else { return }
        Task { [hebrew] in
            do {
                guard let took = try await hebrew.keepInMemory(ifIdleFor: idle) else { return }
                log.notice("hebrew model kept in memory: \(Int(took / .milliseconds(1))) ms")
            } catch {
                log.error("hebrew keep-in-memory run failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Sets the key held for Hebrew, or switches Hebrew off (and frees its memory) with nil.
    func setHebrewKey(_ key: FunctionKey?) {
        cancel(.shortcut)
        hebrewKey = key
        hotkey.functionKeyCode = key?.rawValue
        UserDefaults.standard.set(key?.rawValue ?? 0, forKey: "hebrewKey")
        hebrewKeyTaken = !functionHotkey.register(key)
        if key == nil {
            hebrewGeneration += 1
            hebrewTask?.cancel()
            hebrewTask = nil
            hebrewKeepAlive?.invalidate()
            hebrewKeepAlive = nil
            hebrew.unload()
            hebrewState = .off
        } else {
            prepareHebrew()
        }
    }

    /// A Hebrew press before the model is ready: say why instead of only beeping.
    private func explainHebrewNotReady() {
        let message: String
        switch hebrewState {
        case .downloading(let fraction):
            message = "Downloading the Hebrew model: \(Int(fraction * 100))% of 1.6 GB."
        case .loading, .off:
            message = "The Hebrew model is loading. Try again in a moment."
        case .failed(let reason):
            message = "The Hebrew model didn't load: \(reason) Trying again."
            prepareHebrew()
        case .ready:
            return
        }
        overlay.showResult(message, note: "Hebrew isn't ready yet")
    }

    // MARK: - Settings

    func setHotkey(_ choice: HotkeyChoice) {
        cancel(.shortcut)
        hotkey.choice = choice
        hotkeyChoice = choice
        UserDefaults.standard.set(choice.rawValue, forKey: "hotkey")
    }

    /// nil follows the system default input.
    func selectMicrophone(uid: String?) {
        if isTestingMic { stopMicTest() }
        selectedMicUID = uid
        UserDefaults.standard.set(uid, forKey: "micUID")
        audioQueue.async { [recorder] in
            recorder.preferredDeviceUID = uid
            if !recorder.isRunning { try? recorder.prepare() }
        }
    }

    /// The device dictation will use: the chosen one if it's connected, else the default.
    var activeMic: InputDevice? {
        if let uid = selectedMicUID, let device = inputDevices.first(where: { $0.uid == uid }) { return device }
        return systemDefaultMic
    }

    func inputVolume() -> Float? { activeMic.flatMap { AudioDevices.inputVolume($0.id) } }

    func setInputVolume(_ volume: Float) {
        if let device = activeMic { AudioDevices.setInputVolume(device.id, volume) }
    }

    /// Median of how far recent dictations sat above the room noise, in dB.
    var recentSeparationDb: Float? {
        let gaps = history.entries.prefix(20).compactMap { entry -> Float? in
            guard let peak = entry.peakDb, let noise = entry.noiseDb else { return nil }
            return peak - noise
        }.sorted()
        return gaps.count >= 3 ? gaps[gaps.count / 2] : nil
    }

    var activeMicName: String {
        if let uid = selectedMicUID, let device = inputDevices.first(where: { $0.uid == uid }) { return device.name }
        return systemDefaultMic?.name ?? "No microphone"
    }

    private func refreshDevices() {
        inputDevices = AudioDevices.inputs()
        systemDefaultMic = AudioDevices.defaultInput()
    }

    private func devicesChanged() {
        refreshDevices()
        // The engine is bound to whichever device it was built on; rebuild so the
        // next dictation uses the current default or the chosen mic coming back.
        // A press before the rebuild below builds the engine on the new devices itself.
        audioQueue.async { [recorder] in recorder.invalidate() }
        deviceRebuild?.cancel()
        let rebuild = DispatchWorkItem { [audioQueue, recorder] in
            audioQueue.async {
                guard !recorder.isRunning else { return }
                do {
                    try recorder.prepare()
                } catch {
                    // The next key press builds it again; this only costs that press a
                    // few hundred milliseconds.
                    log.error("microphone rebuild after a device change failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        deviceRebuild = rebuild
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.deviceSettleDelay, execute: rebuild)
    }

    /// How long audio devices must stay unchanged before the engine is rebuilt.
    static let deviceSettleDelay: TimeInterval = 0.5

    // MARK: - Microphone test

    func toggleMicTest() {
        isTestingMic ? stopMicTest() : startMicTest()
    }

    private func startMicTest() {
        guard session == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            NSSound.beep()
            return
        }
        isTestingMic = true
        audioQueue.async { [weak self, recorder] in
            guard let self else { return }
            do { try recorder.start() } catch {
                DispatchQueue.main.async { self.isTestingMic = false }
                return
            }
            var tracker = EnergyTracker(sampleRate: recorder.sampleRate)
            var read = 0
            let started = CFAbsoluteTimeGetCurrent()
            let timer = DispatchSource.makeTimerSource(queue: self.audioQueue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(25))
            timer.setEventHandler { [weak self] in
                let count = recorder.capturedCount
                if count > read {
                    tracker.consume(recorder.samples(from: read, to: count))
                    read = count
                }
                let level = tracker.meterLevel
                let recentPeak = tracker.framesDb.suffix(30).max() ?? -120
                let noise = tracker.noiseFloorDb
                let done = CFAbsoluteTimeGetCurrent() - started > 10
                DispatchQueue.main.async {
                    self?.audioLevels.update(level: level, peakDb: recentPeak, noiseDb: noise)
                    if done { self?.stopMicTest() }
                }
            }
            self.micTestTimer = timer
            timer.resume()
        }
    }

    func stopMicTest() {
        guard isTestingMic else { return }
        isTestingMic = false
        audioLevels.reset()
        audioQueue.async { [weak self, recorder] in
            self?.micTestTimer?.cancel()
            self?.micTestTimer = nil
            recorder.stop()
        }
    }

    // MARK: - History actions

    /// Brings back the app you were in and pastes the text there.
    func pasteIntoLastApp(_ text: String) {
        guard let app = lastExternalApp, !app.isTerminated else {
            TextInserter.copyToClipboard(text)
            return
        }
        app.activate()
        Task { [weak self] in
            for _ in 0..<20 where !app.isActive {
                try? await Task.sleep(for: .milliseconds(25))
            }
            guard let self else { return }
            let target = await self.inserter.targetForDelivery(expectedPID: app.processIdentifier)
            if target == .notEditable {
                if self.session == nil { self.overlay.showTranscript(text) }
            } else {
                self.inserter.paste(text)
            }
        }
    }

    // MARK: - Dictation lifecycle

    /// Refuses a press only when the cursor is in a password field. Secure input alone
    /// isn't enough: it's global, and an app holding it in the background would otherwise
    /// make the key do nothing everywhere.
    private func mayDictateHere() -> Bool {
        guard SecureInput.isOn else { return true }
        let holder = SecureInput.holderDescription()
        let password = inserter.focusIsPasswordField()
        // Focus unreadable: refuse only if the app in front is the one asking for secrecy.
        let refuse = password ?? (SecureInput.holderPID() == NSWorkspace.shared.frontmostApplication?.processIdentifier)
        if refuse {
            log.notice("key down ignored: \(password == nil ? "focus unreadable in the app holding secure input" : "password field has focus", privacy: .public) (secure input held by \(holder, privacy: .public))")
            NSSound.beep()
        } else {
            log.notice("secure input is on (held by \(holder, privacy: .public)), cursor isn't in a password field: dictating")
        }
        return !refuse
    }

    private func keyPressed(_ language: DictationLanguage) {
        let pressed = CFAbsoluteTimeGetCurrent()
        // One dictation key at a time: the other is ignored until this one is let go.
        if let held = heldLanguage, held != language { return }
        let modelReady = language == .hebrew ? hebrewState.isReady : modelState.isReady
        // A cached model may still be warming. Capture now and wait only
        // at decode time. Never start a recording that depends on a download.
        let warming = language == .hebrew
            ? hebrewTask != nil && hebrewVerified && hebrewState == .loading
            : englishTask != nil && modelState == .loading && Transcriber.modelIsPresent
        guard Self.testing || ((modelReady || warming) &&
            (replay != nil || AVCaptureDevice.authorizationStatus(for: .audio) == .authorized))
        else {
            let state = language == .hebrew ? String(describing: hebrewState) : String(describing: modelState)
            log.notice("key down ignored: \(language.rawValue, privacy: .public) model \(state, privacy: .public)")
            NSSound.beep()
            if !modelReady, language == .hebrew {
                explainHebrewNotReady()
            } else if !modelReady {
                if case .failed = modelState {
                    loadModel()
                    overlay.showResult("Retrying the English model.", note: "English unavailable")
                } else {
                    overlay.showResult("The English model is loading.", note: "English unavailable")
                }
            } else {
                overlay.showResult("Allow microphone access in System Settings.", note: "Microphone unavailable")
            }
            return
        }
        heldLanguage = language
        hotkey.functionKeyHeld = language == .hebrew
        if isTestingMic { stopMicTest() }
        if overlay.isShowingResult { overlay.hide() }
        // A new press during the previous dictation's tail finishes that one now.
        if let previous = session {
            audioQueue.async { [weak self] in self?.finish(previous) }
        }
        let current = Session(id: dictationWork.beginRecording(), language: language,
                              sampleRate: 48_000, pressed: pressed)
        session = current
        log.notice("session \(current.id): \(language.rawValue, privacy: .public) key down")

        audioQueue.async { [weak self, recorder] in
            guard let self else { return }
            do {
                try recorder.start()
            } catch {
                current.finished = true
                recorder.invalidate()
                log.error("microphone start failed: \(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.async {
                    guard self.session === current else { return }
                    self.cancel(.shortcut)
                    self.overlay.showResult("Check your microphone in Settings and try again.",
                                            note: "The microphone couldn't start")
                }
                return
            }
            // The device rate is known only once the engine is built.
            current.tracker = EnergyTracker(sampleRate: recorder.sampleRate)
            current.captureStarted = CFAbsoluteTimeGetCurrent()
            let pump = DispatchSource.makeTimerSource(queue: self.audioQueue)
            pump.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
            pump.setEventHandler { [weak self] in self?.pumpTick(current) }
            current.pump = pump
            pump.resume()
        }

        phase = .listening
        // If the model went cold anyway, it comes back while you talk, not after.
        if language == .hebrew { keepHebrewInMemory(ifIdleFor: .seconds(120)) }
        if replay == nil { inserter.prime() }
        DispatchQueue.main.asyncAfter(deadline: .now() + pillDelay) { [weak self] in
            guard let self, self.session === current, self.heldLanguage == language else { return }
            self.overlay.showListening(since: Date(timeIntervalSinceReferenceDate: current.pressed),
                                       tag: language == .hebrew ? "HE" : nil, ready: current.hasAudio,
                                       headless: self.replay != nil)
            current.pillPresented = true
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - current.pressed) * 1000)
            log.notice("session \(current.id): indicator presented after \(elapsed) ms")
        }
        if cleanupWanted, language == .english {
            DispatchQueue.main.asyncAfter(deadline: .now() + minimumHold) { [weak self] in
                guard let self, self.session === current, self.heldLanguage == language else { return }
                Task.detached(priority: .utility) { [cleanup = self.cleanup] in cleanup.prepare() }
            }
        }
        // Live words re-run the model several times a second: cheap for Parakeet, but
        // Whisper would compete with the final pass on the GPU.
        if livePreview, modelReady, language == .english { startLivePreview(current) }
    }

    /// The chime means the device has actually supplied audio. Some headsets
    /// take longer than the minimum hold to switch to microphone mode.
    private func captureReady(_ current: Session) {
        guard session === current, heldLanguage == current.language else { return }
        current.hasAudio = true
        if current.pillPresented { overlay.markListening() }
        guard replay == nil else { return }
        let sound = startSoundOn
        if sound { current.cue.prepare() }
        let delay = max(0, minimumHold - (CFAbsoluteTimeGetCurrent() - current.pressed))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.session === current, self.heldLanguage == current.language else { return }
            let mute = self.muteSpeakers
            let afterCue: @Sendable (Bool) -> Void = { [queue = self.audioQueue, speakers = self.speakerMute] played in
                if played {
                    let elapsed = Int((CFAbsoluteTimeGetCurrent() - current.pressed) * 1000)
                    log.notice("session \(current.id): chime started after \(elapsed) ms")
                }
                guard mute else { return }
                queue.asyncAfter(deadline: .now() + (played ? 0.2 : 0)) {
                    guard !current.finished, current.released == nil else { return }
                    let result = speakers.mute()
                    log.notice("session \(current.id): speakers: \(result, privacy: .public)")
                }
            }
            if sound { current.cue.play(then: afterCue) } else { afterCue(false) }
        }
    }

    /// While the key is held, re-transcribes the last 14 seconds a few times a second
    /// and shows the newest words in the pill. The text you get when you let go still
    /// comes from one full pass over the whole recording.
    private func startLivePreview(_ current: Session) {
        liveTask?.cancel()
        liveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            while !Task.isCancelled, let self, self.session === current, self.phase == .listening {
                // Take one consistent snapshot on the recorder's queue. Stop or a
                // device rebuild must not reset its storage while preview reads it.
                let (samples, rate) = await withCheckedContinuation { continuation in
                    self.audioQueue.async { [recorder = self.recorder] in
                        let rate = recorder.sampleRate
                        let count = recorder.capturedCount
                        let start = max(0, count - Int(rate * 14))
                        continuation.resume(returning: (recorder.samples(from: start, to: count), rate))
                    }
                }
                if !Task.isCancelled, samples.count > Int(rate * 0.4),
                   let pcm = try? await Task.detached(priority: .userInitiated, operation: { [transcriber = self.transcriber] in
                       try transcriber.resample(samples, from: rate)
                   }).value,
                   let text = try? await self.transcriber.preview(pcm),
                   !Task.isCancelled, self.session === current, self.phase == .listening, !text.isEmpty {
                    self.overlay.setLiveText(text)
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    /// `language` is the key that came up; nil (the microphone went away) ends whatever
    /// is held.
    private func keyReleased(_ language: DictationLanguage? = nil) {
        // Not the key that started this dictation, or the dictation was already cancelled.
        if let language, heldLanguage != language { return }
        heldLanguage = nil
        hotkey.functionKeyHeld = false
        guard let current = session else { return }
        current.cue.cancel()
        let released = CFAbsoluteTimeGetCurrent()
        let held = released - current.pressed
        log.notice("session \(current.id): key up after \(Int(held * 1000)) ms")
        liveTask?.cancel()
        if held < minimumHold {
            cancel(.shortcut)
            return
        }
        if current.pillPresented { overlay.showTranscribing() }
        current.destination = NSWorkspace.shared.frontmostApplication?.processIdentifier
        audioQueue.async {
            if current.released == nil { current.released = released }
        }
    }

    /// Typing or clicking after release means the speaker is done; don't keep
    /// listening for more words.
    private func userMovedOn() {
        guard let current = session else { return }
        audioQueue.async { [weak self] in
            guard let self, current.released != nil, !current.finished else { return }
            log.notice("session \(current.id): tail cut short by typing or a click")
            self.finish(current)
        }
    }

    private func cancel(_ reason: HotkeyMonitor.CancelReason = .shortcut) {
        heldLanguage = nil
        hotkey.functionKeyHeld = false
        guard let current = session else { return }
        liveTask?.cancel()
        current.cue.cancel()
        if reason == .escape, CFAbsoluteTimeGetCurrent() - current.pressed >= 2 {
            // Never throw away real speech: transcribe it, keep it in History, show it
            // on the card, but don't paste.
            log.notice("session \(current.id): escape, keeping the speech")
            current.keepOnly = true
            audioQueue.async { [weak self] in
                self?.finish(current)
            }
            return
        }
        log.notice("session \(current.id): cancelled")
        session = nil
        phase = .idle
        audioLevels.reset()
        overlay.hide()
        audioQueue.async { [recorder, speakerMute] in
            guard !current.finished else { return }
            current.finished = true
            current.pump?.cancel()
            recorder.stop()
            speakerMute.restore()
        }
    }

    /// Every 10 ms while recording: meter the new audio, and after release decide
    /// whether the speaker has finished their last word.
    private nonisolated func pumpTick(_ current: Session) {
        guard !current.finished else { return }
        // A rebuilt engine starts cold, so give it longer.
        let timeout = current.captureRebuilt ? max(1.5, recorder.firstAudioTimeout) : recorder.firstAudioTimeout
        if current.firstAudio == nil, let started = current.captureStarted,
           CFAbsoluteTimeGetCurrent() - started > timeout, recorder.capturedCount == 0 {
            noAudioYet(current, waitedMs: Int((CFAbsoluteTimeGetCurrent() - started) * 1000))
            return
        }
        let count = recorder.capturedCount
        if count > current.readIndex {
            let fresh = recorder.samples(from: current.readIndex, to: count)
            current.readIndex = count
            current.tracker.consume(fresh)
            current.lastAudio = CFAbsoluteTimeGetCurrent()
            if current.firstAudio == nil {
                current.firstAudio = current.lastAudio
                DispatchQueue.main.async { [weak self] in self?.captureReady(current) }
            }
        }

        let now = CFAbsoluteTimeGetCurrent()
        if let last = current.lastAudio, recorder.interrupted || now - last > timeout {
            // Preserve samples already spoken on disconnect. The next press
            // builds a new graph, even if the device list never changed.
            log.error("session \(current.id): microphone interrupted, keeping captured audio")
            recorder.invalidate()
            finish(current)
            return
        }
        if now - current.lastMeterPush >= 1.0 / 40 {
            current.lastMeterPush = now
            let level = current.tracker.meterLevel
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session === current else { return }
                self.overlay.push(level: level)
                self.audioLevels.update(level: level)
            }
        }

        if recorder.isNearlyFull {
            log.notice("session \(current.id): reached the recording limit, transcribing what was said")
            finish(current)
            return
        }

        guard let released = current.released else { return }
        let elapsedMs = Int((now - released) * 1000)
        guard tail.shouldStop(elapsedMs: elapsedMs, tracker: current.tracker) else { return }
        finish(current)
    }

    /// The microphone started but nothing came in. Rebuild it once on the devices as
    /// they are now; if that doesn't help either, stop and say so instead of showing
    /// a pill that listens to nothing. Runs on `audioQueue`.
    private nonisolated func noAudioYet(_ current: Session, waitedMs: Int) {
        if !current.captureRebuilt {
            current.captureRebuilt = true
            log.error("session \(current.id): no audio \(waitedMs) ms after the microphone started; rebuilding it")
            do {
                try recorder.rebuildAndRestart()
                current.tracker = EnergyTracker(sampleRate: recorder.sampleRate)
                current.readIndex = 0
                current.captureStarted = CFAbsoluteTimeGetCurrent()
                return
            } catch {
                log.error("session \(current.id): rebuilding the microphone failed: \(error.localizedDescription, privacy: .public)")
            }
        } else {
            log.error("session \(current.id): still no audio after rebuilding the microphone")
        }
        current.finished = true
        current.pump?.cancel()
        recorder.stop()
        speakerMute.restore()
        recorder.invalidate()
        let name = recorder.activeDeviceName ?? "the microphone"
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session === current else { return }
            self.session = nil
            self.heldLanguage = nil
            self.hotkey.functionKeyHeld = false
            self.liveTask?.cancel()
            self.phase = .idle
            self.audioLevels.reset()
            NSSound.beep()
            self.overlay.showResult(
                "Keet isn't getting any sound from \(name).",
                note: "Try again, or pick another microphone in Settings.")
        }
    }

    /// After sleep, USB docks and their microphones can come back with new device
    /// IDs. Rebuild once things have settled so the first dictation doesn't hit a
    /// stale engine.
    private func systemWoke() {
        log.notice("system woke; rebuilding the microphone shortly")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.devicesChanged() }
    }

    /// Stops capture and hands the audio to the model. Runs on `audioQueue`.
    private nonisolated func finish(_ current: Session) {
        guard !current.finished else { return }
        current.finished = true
        current.pump?.cancel()
        if current.released == nil {
            current.cue.cancel()
            current.released = CFAbsoluteTimeGetCurrent()
        }
        let released = current.released!
        let tailMs = Int((CFAbsoluteTimeGetCurrent() - released) * 1000)
        let rate = recorder.sampleRate
        let droppedMs = recorder.droppedMs
        let samples = recorder.stop()
        speakerMute.restore()
        let keptMs = Int(Double(samples.count) / max(rate, 1) * 1000)
        if droppedMs >= 300, droppedMs * 4 >= keptMs + droppedMs {
            // An engine built while the audio devices were changing can come up
            // delivering only every other buffer: exactly half the audio, every
            // dictation, which garbles the words. Load never drops this much, and a
            // freshly built engine is fine, so build one now for the next press.
            log.error("session \(current.id): \(droppedMs) ms of audio lost against \(keptMs) ms kept; the microphone engine is broken, rebuilding it")
            recorder.invalidate()
            do { try recorder.prepare() } catch {
                log.error("session \(current.id): rebuilding the microphone failed: \(error.localizedDescription, privacy: .public)")
            }
        } else if droppedMs > 0 {
            log.error("session \(current.id): \(droppedMs) ms of audio dropped (the Mac was too busy to deliver it)")
        }
        let startLatency = current.firstAudio.map { Int(($0 - current.pressed) * 1000) } ?? -1
        let t = current.tracker
        log.notice("session \(current.id): first audio after \(startLatency) ms, tail \(tailMs) ms, \(samples.count) samples, noise \(Int(t.noiseFloorDb)) dB, threshold \(Int(t.speechThresholdDb)) dB, peak \(Int(t.peakDb)) dB")
        let peak = t.peakDb, noise = t.noiseFloorDb
        DispatchQueue.main.async { [weak self] in
            self?.transcribe(samples, rate: rate, released: released, peakDb: peak, noiseDb: noise,
                             tailMs: tailMs, session: current)
        }
    }

    private func transcribe(
        _ samples: [Float], rate: Double, released: CFAbsoluteTime, peakDb: Float, noiseDb: Float, tailMs: Int,
        session current: Session
    ) {
        let isLatest = dictationWork.isLatest(current.id)
        if session === current {
            session = nil
            heldLanguage = nil
            hotkey.functionKeyHeld = false
            liveTask?.cancel()
        }
        if isLatest {
            audioLevels.reset()
            phase = .transcribing
            overlay.showTranscribing()
        }
        dictationWork.enqueue { [weak self] in
            guard let self else { return }
            if current.language == .english {
                await self.englishTask?.value
            } else if self.hebrewState == .loading, self.hebrewVerified {
                await self.hebrewTask?.value
            }
            let t0 = CFAbsoluteTimeGetCurrent()
            var text = ""
            do {
                let pcm = try await Task.detached(priority: .userInitiated) { [transcriber = self.transcriber] in
                    try transcriber.resample(samples, from: rate)
                }.value
                if let fake = ProcessInfo.processInfo.environment["KEET_FAKE_TEXT"] {
                    text = fake  // insertion tests without the model
                } else if current.language == .hebrew {
                    text = try await self.hebrew.transcribe(pcm)
                } else {
                    text = try await self.transcriber.transcribe(pcm)
                }
            } catch {
                log.error("transcription failed: \(error.localizedDescription, privacy: .public)")
                if self.dictationWork.isLatest(current.id), self.session == nil {
                    self.phase = .idle
                    guard self.replay == nil else { return }
                    self.overlay.showResult("Try again. If this keeps happening, reopen Keet.",
                                            note: "The speech couldn't be transcribed")
                }
                return
            }
            let transcribeMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            var cleaned: Cleanup.Result?
            // The cleanup and the Dictionary are built for English.
            if self.cleanupWanted, current.language == .english, !text.isEmpty {
                let result = await self.cleanup.clean(text, protecting: self.dictionary.words.map(\.text))
                log.notice("session \(current.id): cleanup \(result.ms) ms, \(result.note, privacy: .public)")
                cleaned = result
            }
            let keepOnly = current.keepOnly
            let target: TextInserter.Target
            if keepOnly || text.isEmpty { target = .notEditable }
            else if self.replay != nil { target = .editable(needsLeadingSpace: false) }
            else { target = await self.inserter.targetForDelivery(expectedPID: current.destination) }
            let latencyMs = Int((CFAbsoluteTimeGetCurrent() - released) * 1000)
            self.deliver(cleaned?.text ?? text, raw: cleaned?.changed == true ? text : nil, language: current.language,
                         ownsOverlay: self.dictationWork.isLatest(current.id),
                         audioSeconds: Double(samples.count) / max(rate, 1),
                         released: released, sessionID: current.id, peakDb: peakDb, noiseDb: noiseDb,
                         timing: (tailMs, transcribeMs, cleaned?.ms), keepOnly: keepOnly, target: target)
            log.notice("session \(current.id): transcribe \(transcribeMs) ms, release to text \(latencyMs) ms")
        }
    }

    /// Unmutes the speakers if a dictation had them muted. Called when Keet quits.
    func restoreAfterQuit() {
        speakerMute.restore()
        inserter.restoreClipboard()
    }

    /// Cleanup is on and this isn't an insertion test. Whether Apple Intelligence can
    /// run it is checked off the main thread, so key down stays fast.
    private var cleanupWanted: Bool {
        aiCleanup && !Self.testing && ProcessInfo.processInfo.environment["KEET_FAKE_TEXT"] == nil
    }

    private func deliver(
        _ text: String, raw: String?, language: DictationLanguage, ownsOverlay: Bool, audioSeconds: Double,
        released: CFAbsoluteTime, sessionID: Int, peakDb: Float, noiseDb: Float, timing: (tail: Int, model: Int, cleanup: Int?), keepOnly: Bool,
        target: TextInserter.Target
    ) {
        // A newer dictation may already be showing its pill; leave that alone.
        if ownsOverlay && session == nil { phase = .idle }
        let ownsOverlay = ownsOverlay && session == nil && replay == nil
        guard !text.isEmpty else {
            if ownsOverlay {
                if audioSeconds < 0.1 {
                    overlay.showResult("Wait for the start sound before speaking.", note: "No audio captured")
                } else {
                    overlay.hide()
                }
            }
            return
        }
        func elapsedMs() -> Int { Int((CFAbsoluteTimeGetCurrent() - released) * 1000) }
        if keepOnly {
            if ownsOverlay { overlay.showResult(text, note: "Cancelled, not pasted. Saved in History.") }
            let app = NSWorkspace.shared.frontmostApplication
            history.add(Dictation(
                date: Date(), text: text, appName: app?.localizedName, bundleID: app?.bundleIdentifier,
                audioSeconds: audioSeconds, latencyMs: elapsedMs(), delivery: .cancelled, peakDb: peakDb, noiseDb: noiseDb,
                tailMs: timing.tail, transcribeMs: timing.model, rawText: raw, cleanupMs: timing.cleanup,
                language: language))
            return
        }
        let app = NSWorkspace.shared.frontmostApplication
        // Include the clipboard snapshot, write and actual paste event in
        // History. The receiving app may render the text on a later frame.
        let delivery: Dictation.Delivery
        let latencyMs: Int
        switch target {
        case .editable, .unknown:
            let prefix: String
            if case .editable(true) = target { prefix = " " } else { prefix = "" }
            if ownsOverlay, target == .unknown {
                let posted = inserter.copyTranscript(text, alsoPaste: true)
                latencyMs = elapsedMs()
                delivery = posted ? .pasted : .card
                overlay.showTranscript(text, pasteAttempt: posted)
            } else {
                inserter.paste(prefix + text)
                latencyMs = elapsedMs()
                delivery = .pasted
                if ownsOverlay { overlay.hide() }
            }
            if delivery == .pasted {
                log.notice("session \(sessionID): release to paste event \(latencyMs) ms")
            }
        case .notEditable:
            delivery = .card
            if ownsOverlay { overlay.showTranscript(text) }
            latencyMs = elapsedMs()
        }
        history.add(Dictation(
            date: Date(), text: text, appName: app?.localizedName, bundleID: app?.bundleIdentifier,
            audioSeconds: audioSeconds, latencyMs: latencyMs, delivery: delivery, peakDb: peakDb, noiseDb: noiseDb,
            tailMs: timing.tail, transcribeMs: timing.model, rawText: raw, cleanupMs: timing.cleanup,
            language: language))
    }
}
