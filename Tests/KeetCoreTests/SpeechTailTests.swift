import Foundation
import Testing
@testable import KeetCore

/// Builds 16 kHz test audio from (level in dBFS, milliseconds) segments. Each segment
/// is a 220 Hz tone at that RMS, plus a little noise so no frame is digital silence.
private func audio(_ segments: [(db: Float, ms: Int)]) -> [Float] {
    var out: [Float] = []
    var phase: Float = 0
    for segment in segments {
        let amplitude = pow(Float(10), segment.db / 20) * Float(2).squareRoot()
        for _ in 0..<(segment.ms * 16) {
            out.append(amplitude * sin(phase) + Float.random(in: -1e-5...1e-5))
            phase += 2 * .pi * 220 / 16_000
        }
    }
    return out
}

/// Runs the tail rule from `releaseMs` into the audio; returns where capture stops (ms).
private func tailStop(_ samples: [Float], releaseMs: Int, policy: TailPolicy = TailPolicy()) -> Int {
    var tracker = EnergyTracker(sampleRate: 16_000)
    tracker.consume(Array(samples[0..<(releaseMs * 16)]))
    var elapsed = 0
    var position = releaseMs * 16
    while !policy.shouldStop(elapsedMs: elapsed, tracker: tracker),
          position + 160 <= samples.count {
        tracker.consume(Array(samples[position..<(position + 160)]))
        position += 160
        elapsed += 10
    }
    return position / 16
}

@Test func tailWaitsForASoftWordEnding() {
    // Speech, then a quiet fricative ("ff") that trails 120 ms past the key release.
    let samples = audio([(-60, 100), (-20, 1500), (-50, 120), (-62, 1000)])
    let speechEnds = 100 + 1500 + 120
    let stop = tailStop(samples, releaseMs: 1600)
    #expect(stop >= speechEnds)
    #expect(stop <= speechEnds + TailPolicy().quietMs + 20)
}

@Test func tailIsShortWhenSpeakerAlreadyStopped() {
    let samples = audio([(-60, 100), (-20, 1500), (-62, 1500)])
    // Released 400 ms after the last word: nothing left to wait for.
    let stop = tailStop(samples, releaseMs: 2000)
    #expect(stop - 2000 == TailPolicy().minimumMs)
}

@Test func tailNeverExceedsTheCap() {
    let samples = audio([(-60, 100), (-20, 4000)])
    let stop = tailStop(samples, releaseMs: 1000)
    #expect(stop - 1000 <= TailPolicy().maximumMs + 10)
}

@Test func roomWithoutSpeechStillReadsAsQuiet() {
    // A stray press with nothing said. The threshold must stay above the room
    // noise, or the tail runs to its cap (the 700 ms tails seen on real mics).
    let samples = audio([(-52, 600), (-52, 1000)])
    var tracker = EnergyTracker(sampleRate: 16_000)
    tracker.consume(Array(samples[0..<(600 * 16)]))
    #expect(tracker.speechThresholdDb >= tracker.noiseFloorDb + 6)
    #expect(tailStop(samples, releaseMs: 600) - 600 < 100)
}

@Test func noiseFloorComesFromTheLeadIn() {
    // Talking over nearly the whole hold: the percentile alone would land on speech.
    var tracker = EnergyTracker(sampleRate: 16_000)
    tracker.consume(audio([(-58, 90), (-22, 3000)]))
    #expect(tracker.noiseFloorDb < -50)
}

@Test func digitalSilenceDuringDeviceStartupDoesNotHoldTheTailOpen() {
    let samples = [Float](repeating: 0, count: 1_600)
        + audio([(-54, 300), (-31, 1_000), (-54, 1_000)])
    let stop = tailStop(samples, releaseMs: 1_400)
    #expect(stop - 1_400 <= 180)
}

@Test func overloadNeverMakesMeterInvalidOrSilent() {
    var tracker = EnergyTracker(sampleRate: 16_000)
    tracker.consume([Float](repeating: 0.9, count: 1_600))
    #expect(tracker.meterLevel.isFinite)
    #expect(tracker.meterLevel > 0.9)
}

@Test func paddingOnlyProtectsActiveEndingsInsideOneWindow() {
    let cutoff = audio([(-20, 1_000)])
    #expect(Transcriber.paddingDuration(cutoff) == 300)
    #expect(Transcriber.paddingDuration(cutoff + audio([(-58, 100)])) == 0)
    #expect(Transcriber.paddingDuration([Float](repeating: 0.25, count: 235_000)) == 0)
    #expect(Transcriber.paddingDuration([Float](repeating: 0.25, count: 234_560)) == 300)
}

@Test func mutedInputNeverReachesEitherDecoder() async throws {
    let silence = [Float](repeating: 0, count: 16_000)
    #expect(try await Transcriber().transcribe(silence) == "")
    #expect(try await HebrewTranscriber().transcribe(silence) == "")
    #expect(Transcriber.hasSignal(audio([(-70, 100)])))
}

/// The keep-in-memory timer can fire just after Hebrew is switched off.
@Test func keepingAnUnloadedHebrewModelInMemoryDoesNothing() async throws {
    #expect(try await HebrewTranscriber().keepInMemory(ifIdleFor: .zero) == nil)
}

@Test func loneNoiseSpikesDontHoldTheTailOpen() {
    // A quiet microphone: speech only 18 dB over the room, then a room with clicks.
    var segments: [(db: Float, ms: Int)] = [(-56, 100), (-38, 1500)]
    for _ in 0..<40 { segments += [(-56, 20), (-46, 10)] }  // a 10 ms spike every 30 ms
    let samples = audio(segments)
    let stop = tailStop(samples, releaseMs: 1600)
    #expect(stop - 1600 < TailPolicy().maximumMs)
}

@Test func clearSpeechFinishesSoonerOnlyAfterReturningToTheRoomFloor() {
    let clean = audio([(-60, 200), (-25, 800), (-60, 800)])
    let noisy = audio([(-46, 200), (-25, 800), (-46, 800)])
    let faint = audio([(-60, 200), (-47, 800), (-60, 800)])
    #expect(tailStop(clean, releaseMs: 1000) == 1100)
    #expect(tailStop(noisy, releaseMs: 1000) == 1150)
    #expect(tailStop(faint, releaseMs: 1000) == 1150)
}

@Test func belowThresholdFricativeRetainsTheFullMargin() {
    // The final consonant is too soft to reset the speech detector but
    // too loud to qualify for early completion.
    let speech = audio([(-60, 200), (-25, 800), (-54, 130), (-60, 300)])
    #expect(tailStop(speech, releaseMs: 1000) == 1150)
}
