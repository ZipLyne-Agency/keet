import CoreML
import FluidAudio
import Foundation

/// Parakeet Unified 0.6B (English) through FluidAudio's offline batch manager.
/// The encoder runs on the Neural Engine; decoding runs on the CPU.
public final class Transcriber: @unchecked Sendable {
    public static let sampleRate = 16_000

    public static let modelDirectory: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("FluidAudio/Models/parakeet-unified-en-0.6b", isDirectory: true)

    // Weight files are written last (and only after a checksum passes), so their
    // presence means the bundle is complete. CoreML crashes on a partial bundle.
    private static let requiredFiles = [
        ModelNames.ParakeetUnified.offlineEncoderInt8File + "/weights/weight.bin",
        ModelNames.ParakeetUnified.decoderFile + "/weights/weight.bin",
        ModelNames.ParakeetUnified.jointDecisionFile + "/weights/weight.bin",
        ModelNames.ParakeetUnified.vocab,
    ]

    private let converter = AudioConverter()
    private let manager = UnifiedAsrManager()
    private let lock = NSLock()
    private var ctcLoad: Task<CtcModels, Error>?
    private var vocabularyVersion = 0
    private var boosting: DictionaryPass?

    private struct DictionaryPass: Sendable {
        let words: [VocabularyWord]
        let models: CtcModels
        let spotter: CtcKeywordSpotter
        let rescorer: VocabularyRescorer
        let config: ContextBiasingConstants.VocabSizeConfig
        let similarity: Float

        // Only the acoustic scores feed ctcTokenRescore. Asking for detections too
        // searches every dictionary term twice. Compute scores alongside Parakeet.
        func scores(_ samples: [Float]) async -> DictionaryScores? {
            if let fast = try? await DictionaryScores.predict(samples, models: models) { return fast }
            // Support other model layouts without dropping the dictionary.
            guard let scores = try? await spotter.spotKeywordsWithLogProbs(
                audioSamples: samples, customVocabulary: CustomVocabularyContext(terms: [])) else { return nil }
            return DictionaryScores(logProbs: scores.logProbs, frameDuration: scores.frameDuration)
        }
    }

    public init() {}

    /// A word the model should prefer, with what it tends to hear instead.
    public struct VocabularyWord: Sendable, Equatable {
        public let text: String
        public let heardAs: [String]

        public init(text: String, heardAs: [String] = []) {
            self.text = text
            self.heardAs = heardAs
        }
    }

    /// How alike a heard word must be to a dictionary word (or one of its "heard as"
    /// spellings) before it can be replaced. FluidAudio's default (about 0.5) let
    /// "headline" become "HotLyne" through the alias "hotline"; 0.7 kept every real fix
    /// in testing and removed both false ones. KEET_VOCAB_MINSIM overrides it.
    static let termMinSimilarity: Float = 0.7
    /// Short words are one letter away from common English: at 0.7, "Keet" replaced
    /// every "keep" and "meet". Up to five letters, a heard word must match the
    /// dictionary word or one of its "heard as" spellings exactly (0.85 rules out any
    /// single-letter difference at that length).
    static let shortTermMinSimilarity: Float = 0.85

    static func minSimilarity(for term: String) -> Float {
        if let override = ProcessInfo.processInfo.environment["KEET_VOCAB_MINSIM"].flatMap(Float.init) { return override }
        return term.count <= 5 ? shortTermMinSimilarity : termMinSimilarity
    }

    /// Whether the word-spotting model the Dictionary needs is on disk.
    public static var dictionaryModelIsPresent: Bool {
        CtcModels.modelsExist(at: CtcModels.defaultCacheDirectory())
    }

    /// Makes the model prefer these words. The first call loads (or downloads, about
    /// 100 MB) Parakeet CTC 110M, which spots the words in the audio; a transcript word
    /// is replaced only when the audio supports the dictionary word better and
    /// VocabularyGuard agrees the swap is safe.
    public func setVocabulary(_ words: [VocabularyWord]) async throws {
        try Task.checkCancellation()
        let (version, task) = lock.withLock { () -> (Int, Task<CtcModels, Error>?) in
            vocabularyVersion += 1
            if words.isEmpty {
                boosting = nil
                return (vocabularyVersion, nil)
            }
            if ctcLoad == nil {
                ctcLoad = Task {
                    let directory = CtcModels.defaultCacheDirectory()
                    return CtcModels.modelsExist(at: directory)
                        ? try await CtcModels.load(from: directory)
                        : try await CtcModels.downloadAndLoad()
                }
            }
            return (vocabularyVersion, ctcLoad)
        }
        guard let task else { return }
        let models: CtcModels
        do { models = try await task.value }
        catch {
            lock.withLock { if ctcLoad == task { ctcLoad = nil } }
            throw error
        }
        try Task.checkCancellation()
        let directory = CtcModels.defaultCacheDirectory(for: models.variant)
        let tokenizer = try await CtcTokenizer.load(from: directory)
        let context = CustomVocabularyContext(terms: words.compactMap { word in
            let ids = tokenizer.encode(word.text)
            guard !ids.isEmpty else { return nil }
            return CustomVocabularyTerm(
                text: word.text, aliases: word.heardAs.isEmpty ? nil : word.heardAs,
                ctcTokenIds: ids, minSimilarity: Self.minSimilarity(for: word.text))
        })
        let spotter = CtcKeywordSpotter(models: models, blankId: models.vocabulary.count)
        let rescorer = try await VocabularyRescorer.create(
            spotter: spotter, vocabulary: context, config: VocabularyBoostingSession.itnDefaultConfig,
            ctcModelDirectory: directory)
        let config = ContextBiasingConstants.rescorerConfig(forVocabSize: context.terms.count)
        let pass = DictionaryPass(words: words, models: models, spotter: spotter, rescorer: rescorer, config: config,
                                  similarity: max(config.minSimilarity, context.minSimilarity))
        try Task.checkCancellation()
        lock.withLock { if version == vocabularyVersion { boosting = pass } }
    }

    public static var modelIsPresent: Bool {
        requiredFiles.allSatisfy {
            FileManager.default.fileExists(atPath: modelDirectory.appendingPathComponent($0).path)
        }
    }

    public func warmDictionary() async throws {
        guard let pass = lock.withLock({ boosting }) else { return }
        try Task.checkCancellation()
        _ = await pass.scores(Self.quietPad(ms: 1000))
    }

    /// Loads the model from the local cache, downloading it first when it is missing.
    public func load() async throws {
        if Self.modelIsPresent {
            try await manager.loadModels(from: Self.modelDirectory)
        } else {
            try await manager.loadModels(to: nil, configuration: nil, progressHandler: nil)
        }
    }

    /// The first prediction compiles the Neural Engine plan, so run one at launch
    /// instead of making the first dictation of the day wait for it.
    public func warmUp() async throws {
        var noise = [Float](repeating: 0, count: Self.sampleRate)
        for i in noise.indices { noise[i] = Float.random(in: -1e-4...1e-4) }
        _ = try await manager.transcribe(noise)
    }

    /// Short utterances ending on a faint consonant benefit from decoder
    /// context. Padding is synthetic, with no extra microphone time, and must
    /// never turn one encoder window into two.
    public func transcribe(_ samples: [Float], trailingPadMs: Int? = nil) async throws -> String {
        guard samples.count >= Self.sampleRate / 10, Self.hasSignal(samples) else { return "" }
        var input = samples
        let padMs = Self.paddingDuration(samples, requested: trailingPadMs)
        if padMs > 0 {
            input.append(contentsOf: Self.quietPad(ms: padMs))
        }
        guard let pass = lock.withLock({ boosting }) else {
            return try await manager.transcribe(input).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let audio = input
        async let scores = pass.scores(audio)
        let plain = try await manager.transcribeWithTimings(audio)
        let fallback = plain.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plain.tokenTimings.isEmpty, let evidence = await scores, !evidence.logProbs.isEmpty else {
            return fallback
        }
        let rescored = pass.rescorer.ctcTokenRescore(
            transcript: plain.text, tokenTimings: plain.tokenTimings, logProbs: evidence.logProbs,
            frameDuration: evidence.frameDuration, cbw: pass.config.cbw, marginSeconds: 0.5,
            minSimilarity: pass.similarity)
        guard rescored.wasModified else { return fallback }
        let swaps = rescored.replacements.filter(\.shouldReplace).compactMap { result in
            result.replacementWord.map { VocabularyGuard.Swap(heard: result.originalWord, term: $0) }
        }
        return VocabularyGuard.apply(swaps, to: plain.text, words: pass.words, isEnglishWord: EnglishWords.contains)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Muted devices and digital silence can make a decoder invent words.
    /// Stop at the first sample above one 16-bit quantization step.
    static func hasSignal(_ samples: [Float]) -> Bool {
        samples.contains { abs($0) > 1.0 / 32768 }
    }

    /// Interim words are replaced by the complete, dictionary-checked final pass.
    public func preview(_ samples: [Float]) async throws -> String {
        try Task.checkCancellation()
        return try await manager.transcribe(samples).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func paddingDuration(_ samples: [Float], requested: Int? = nil) -> Int {
        let frame = 1280 // FluidAudio Unified's 80 ms encoder frame.
        let remaining = (15 * sampleRate / frame) * frame - samples.count
        let duration = requested ?? 300
        guard duration > 0, duration <= 500, remaining >= duration * (sampleRate / 1000) else { return 0 }
        if requested == nil {
            // Leave a natural quiet tail alone. Only supply context to a clip
            // ending in activity (RMS above -46 dBFS in the final frame).
            let last = samples.suffix(frame)
            guard last.reduce(Float(0), { $0 + $1 * $1 }) > Float(last.count) * 0.000025 else { return 0 }
        }
        return duration
    }

    /// Near-silent dither rather than exact zeros, so the per-feature mel
    /// normalization never sees a run of log(0).
    static func quietPad(ms: Int) -> [Float] {
        Array(dither.prefix(sampleRate * ms / 1000))
    }

    private static let dither: [Float] = {
        var state: UInt32 = 42
        return (0..<sampleRate).map { _ in
            state = state &* 1664525 &+ 1013904223
            return (Float(state) / Float(UInt32.max) - 0.5) * 6e-5
        }
    }()

    public func resample(_ samples: [Float], from rate: Double) throws -> [Float] {
        if rate == Double(Self.sampleRate) { return samples }
        return try converter.resample(samples, from: rate)
    }

    public func loadAudioFile(_ url: URL) throws -> [Float] {
        try converter.resampleAudioFile(url)
    }
}
