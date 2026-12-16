import Foundation
import Testing
@testable import KeetCore

/// AVAudioEngine raises Objective-C exceptions (format mismatch while devices change).
/// Uncaught, one of those ended Keet on 2026-11-08 and left the dictation key dead.
struct AudioRecorderGuardTests {
    @Test func missingFixtureNeverFallsThroughToTheRealMicrophone() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let recorder = AudioRecorder(testAudioFile: url)
        #expect(throws: AudioRecorder.RecorderError.self) { try recorder.prepare() }
        #expect(!recorder.isRunning)
        #expect(recorder.engineBuildCount == 0)
    }

    @Test func interleavedUSBInputKeepsOneChannelAndRejectsStaleRanges() {
        let store = SampleStore(capacity: 3)
        let stereo: [Float] = [0.1, 1, 0.2, 2, 0.3, 3, 0.4, 4]
        stereo.withUnsafeBufferPointer { store.append($0.baseAddress!, frames: 4, stride: 2) }
        #expect(store.count == 3)
        #expect(store.copy(from: 0, to: 3) == [0.1, 0.2, 0.3])
        #expect(store.copy(from: -1, to: 1).isEmpty)
        store.reset()
        #expect(store.copy(from: 0, to: 3).isEmpty)
        let rebuilt = SampleStore(capacity: 3)
        store.interrupt()
        #expect(store.interrupted)
        #expect(!rebuilt.interrupted)
    }

    @Test func gapTrackingDoesNotLeakAcrossRecordings() {
        let store = SampleStore(capacity: 500)
        store.noteSampleTime(0, frames: 100)
        store.noteSampleTime(160, frames: 100)
        #expect(store.droppedFrames == 60)
        store.reset()
        store.noteSampleTime(12345, frames: 100)
        #expect(store.droppedFrames == 0)
    }
    @Test func exceptionBecomesAnError() {
        var reason = ""
        do {
            try AudioRecorder.guarded {
                NSException(name: NSExceptionName("com.apple.coreaudio.avfaudio"),
                            reason: "Input HW format and tap format not matching", userInfo: nil).raise()
            }
            Issue.record("expected a thrown error")
        } catch AudioRecorder.RecorderError.engine(let message) {
            reason = message
        } catch {
            Issue.record("unexpected error \(error)")
        }
        #expect(reason.contains("format not matching"))
    }

    @Test func swiftErrorsAndValuesPassThrough() throws {
        #expect(try AudioRecorder.guarded { 42 } == 42)
        #expect(throws: AudioRecorder.RecorderError.self) {
            try AudioRecorder.guarded { throw AudioRecorder.RecorderError.noInputDevice }
        }
    }
}
