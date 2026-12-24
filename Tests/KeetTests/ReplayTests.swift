import AppKit
import KeetCore
import Testing
@testable import Keet

/// Optional integration test with local voices and models. See docs/REMAKE.md.
/// The injected pasteboard and keystroke callback never touch the focused app.
@MainActor
@Suite(.serialized)
struct ReplayTests {
    @Test func cancelledCueCannotPlayAfterAnotherPress() async {
        let cue = StartSound()
        cue.cancel()
        let played = await withCheckedContinuation { continuation in
            cue.play { continuation.resume(returning: $0) }
        }
        #expect(!played)
    }

    @Test func aBurstOfPressesChimesOnce() {
        var gate = CueGate()
        let start = ContinuousClock.now
        #expect(!gate.suppresses(at: start))
        gate.played(at: start)
        #expect(gate.suppresses(at: start + .milliseconds(430)))
        #expect(gate.suppresses(at: start + .milliseconds(1_400)))
        #expect(!gate.suppresses(at: start + .milliseconds(1_600)))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KEET_SILENT_CUE_TEST"] == "1"))
    func coldOutputKeepsMainActorResponsive() async throws {
        for cancel in [false, true, false] {
            let cue = StartSound()
            let start = ContinuousClock.now
            cue.prepare(volume: 0)
            try await Task.sleep(for: .milliseconds(40))
            let tick = start.duration(to: .now)
            #expect(tick < .milliseconds(150))
            if cancel { cue.cancel() }
            let played = await withCheckedContinuation { continuation in
                cue.play { continuation.resume(returning: $0) }
            }
            #expect(played == !cancel)
            print("Silent cue main actor tick \(tick), output returned \(start.duration(to: .now)), cancelled \(cancel)")
            try await Task.sleep(for: .milliseconds(950))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KEET_REPLAY_DIR"] != nil))
    func replayBothKeys() async throws {
        let directory = try #require(ProcessInfo.processInfo.environment["KEET_REPLAY_DIR"])
        try #require(Transcriber.modelIsPresent)
        try #require(HebrewTranscriber.modelIsPresent)
        for language in [DictationLanguage.english, .hebrew] {
            let english = language == .english
            let url = URL(fileURLWithPath: directory).appendingPathComponent(english ? "en/11.wav" : "he/0.wav")
            let audio = try AudioRecorder.loadMono(url)
            let duration = Double(audio.samples.count) / audio.rate
            let expected = english ? "grab the milk" : "שלום לכולם"
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.setString("Original", forType: .string)
            var pastes: [String] = []
            var releases: [CFAbsoluteTime] = []
            var posted: [CFAbsoluteTime] = []
            let inserter = TextInserter(pasteboard: board) {
                pastes.append(board.string(forType: .string) ?? "")
                posted.append(CFAbsoluteTimeGetCurrent())
            }
            let history = HistoryStore(sample: [])
            let controller = AppController(history: history, dictionary: DictionaryStore(sample: []),
                replay: .init(audio: url, language: language, inserter: inserter))
            if english {
                // Start talking while the cached English model is still warming.
                controller.loadModel()
                #expect(controller.modelState == .loading)
            } else {
                controller.prepareHebrew()
                let limit = ContinuousClock.now.advanced(by: .seconds(90))
                while !controller.hebrewState.isReady, ContinuousClock.now < limit {
                    if case .failed = controller.hebrewState { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                try #require(controller.hebrewState.isReady)
            }
            let down = english ? controller.hotkey.onPress : controller.functionHotkey.onPress
            let up = english ? controller.hotkey.onRelease : controller.functionHotkey.onRelease
            down()
            up()
            #expect(controller.phase == .idle)
            // The second press arrives during the first recording's tail.
            for _ in 0..<2 {
                let press = ContinuousClock.now
                down()
                try #require(controller.phase == .listening)
                while controller.overlay.model.phase != .listening, press.duration(to: .now) < .milliseconds(150) {
                    try await Task.sleep(for: .milliseconds(2))
                }
                let feedback = press.duration(to: .now)
                print("Replay \(language.rawValue) press to ready indicator: \(feedback)")
                #expect(controller.overlay.model.phase == .listening)
                #expect(feedback < .milliseconds(150))
                try await Task.sleep(until: press.advanced(by: .seconds(duration + 0.08)), clock: .continuous)
                up()
                releases.append(CFAbsoluteTimeGetCurrent())
                #expect(controller.overlay.model.phase == .transcribing)
            }
            let limit = ContinuousClock.now.advanced(by: .seconds(90))
            while history.entries.count < 2, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(history.entries.count == 2)
            #expect(controller.phase == .idle)
            #expect(pastes == history.entries.reversed().map(\.text))
            try #require(posted.count == releases.count)
            for (index, row) in history.entries.reversed().enumerated() {
                // up() has returned by the time we record release. The time
                // recorded by the controller must include the entire post.
                #expect(row.latencyMs >= Int((posted[index] - releases[index]) * 1000))
                #expect(row.language == language)
                #expect(row.delivery == .pasted)
                #expect(row.text.lowercased().trimmingCharacters(in: .punctuationCharacters) == expected)
                print("Replay \(language.rawValue) release to private pasteboard: \(row.latencyMs) ms")
            }
            controller.restoreAfterQuit()
            #expect(board.string(forType: .string) == "Original")
        }
    }
}
