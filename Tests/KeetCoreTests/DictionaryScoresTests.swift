import CoreML
import FluidAudio
import Foundation
import Testing
@testable import KeetCore

struct DictionaryScoresTests {
    @Test func frameBoundariesAndLayouts() throws {
        for shape: [NSNumber] in [[1, 4, 3], [1, 3, 1, 4]] {
            for type: MLMultiArrayDataType in [.float16, .float32] {
                let raw = try MLMultiArray(shape: shape, dataType: type)
                for i in 0..<4 {
                    for j in 0..<3 {
                        let index = shape.count == 3 ? [0, i, j] : [0, j, 0, i]
                        raw[index.map { NSNumber(value: $0) }] = NSNumber(value: i == j ? 10 : 0)
                    }
                }
                let first = try #require(DictionaryScores.read(raw, samples: 60_000))
                #expect(first.logProbs.count == 1)
                let next = try #require(DictionaryScores.read(raw, samples: 60_001))
                #expect(next.logProbs.count == 2)
                #expect(next.logProbs[0][0] > -0.001)
                #expect(next.logProbs[1][1] > -0.001)
                #expect(next.logProbs[1][0] < -9.9)
                #expect(DictionaryScores.read(raw, samples: 240_001) == nil)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KEET_REPLAY_DIR"] != nil))
    func matchesReferenceOnDevice() async throws {
        let dir = try #require(ProcessInfo.processInfo.environment["KEET_REPLAY_DIR"])
        let url = URL(fileURLWithPath: dir).appendingPathComponent("en/11.wav")
        let clip = try AudioRecorder.loadMono(url)
        try #require(clip.rate == 16_000)
        let models = try await CtcModels.load(from: CtcModels.defaultCacheDirectory())
        let reference = CtcKeywordSpotter(models: models, blankId: models.vocabulary.count)
        let window = ASRConstants.maxModelSamples
        let twoWindows = window * 2 - ASRConstants.sampleRate * 2
        let full = Array(repeating: clip.samples, count: 1 + twoWindows / clip.samples.count).flatMap { $0 }
        for size in [1_601, clip.samples.count, 80_001, window, window + 1, twoWindows] {
            let samples = Array(full.prefix(size))
            let old = try await reference.spotKeywordsWithLogProbs(
                audioSamples: samples, customVocabulary: CustomVocabularyContext(terms: []))
            let new = try #require(try await DictionaryScores.predict(samples, models: models))
            #expect(old.frameDuration == new.frameDuration)
            try #require(old.logProbs.count == new.logProbs.count)
            // FluidAudio leaves unused MLMultiArray storage untouched. Feed
            // explicit silence so both models score exactly the same audio.
            let capacity = size > window ? twoWindows : window
            let padded = samples + Array(repeating: Float(0), count: capacity - size)
            let known = try await reference.spotKeywordsWithLogProbs(
                audioSamples: padded, customVocabulary: CustomVocabularyContext(terms: []))
            try #require(known.logProbs.count >= new.logProbs.count)
            let differences = zip(known.logProbs, new.logProbs).filter { $0 != $1 }.count
            #expect(differences == 0)
        }
    }
}
