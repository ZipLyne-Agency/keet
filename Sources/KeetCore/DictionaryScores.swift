import CoreML
import FluidAudio
import Foundation

/// The CTC path for FluidAudio 0.17.4. Use the same models,
/// frame boundaries and Float reductions, without boxing every sample and
/// every logit as NSNumber or normalizing frames we will discard.
struct DictionaryScores: Sendable {
    let logProbs: [[Float]]
    let frameDuration: Double

    static func predict(_ samples: [Float], models: CtcModels) async throws -> Self? {
        let window = ASRConstants.maxModelSamples
        guard samples.count > window else { return try await predictWindow(samples, models: models) }
        // Match FluidAudio's two-second overlap, averaging probabilities
        // in log space. Keep only the accumulated frames and one window.
        let overlap = ASRConstants.sampleRate * 2
        guard let first = try await predictWindow(Array(samples.prefix(window)), models: models) else { return nil }
        var merged = first.logProbs
        var end = window
        while end < samples.count {
            let start = end - overlap
            end = min(samples.count, start + window)
            guard let part = try await predictWindow(Array(samples[start..<end]), models: models) else { return nil }
            let n = min(Int(2 / first.frameDuration), merged.count, part.logProbs.count)
            for i in 0..<n {
                let index = merged.count - n + i
                let incoming = part.logProbs[i]
                guard incoming.count == merged[index].count else { return nil }
                for j in incoming.indices {
                    let a = merged[index][j], b = incoming[j]
                    let peak = max(a, b)
                    if peak != -.infinity {
                        merged[index][j] = peak + logf(expf(a - peak) + expf(b - peak)) - logf(2)
                    }
                }
            }
            merged.append(contentsOf: part.logProbs.dropFirst(n))
        }
        return Self(logProbs: merged, frameDuration: first.frameDuration)
    }

    private static func predictWindow(_ samples: [Float], models: CtcModels) async throws -> Self? {
        let capacity = ASRConstants.maxModelSamples
        guard !samples.isEmpty, samples.count <= capacity,
              ContextBiasingConstants.ctcTemperature == 1, ContextBiasingConstants.blankBias == 0,
              let spec = models.melSpectrogram.modelDescription.inputDescriptionsByName["audio"]?.multiArrayConstraint,
              spec.shape.map(\.intValue) == [capacity] || spec.shape.map(\.intValue) == [1, capacity],
              spec.dataType == .float32 || spec.dataType == .float16 else { return nil }
        let input = try MLMultiArray(shape: spec.shape, dataType: spec.dataType)
        guard input.strides.last?.intValue == 1 else { return nil }
        input.withUnsafeMutableBytes { bytes, _ in
            // Core ML may reuse storage. The unused part must be silent.
            bytes.initializeMemory(as: UInt8.self, repeating: 0)
            if spec.dataType == .float32 {
                samples.withUnsafeBytes { bytes.copyMemory(from: $0) }
            } else {
                let values = bytes.bindMemory(to: Float16.self)
                for i in samples.indices { values[i] = Float16(samples[i]) }
            }
        }
        func length(_ n: Int) throws -> MLMultiArray {
            let array = try MLMultiArray(shape: [1], dataType: .int32)
            array[0] = NSNumber(value: n)
            return array
        }
        let mel = try await models.melSpectrogram.compatPrediction(
            from: MLDictionaryFeatureProvider(dictionary: ["audio": input, "audio_length": try length(samples.count)]),
            options: AsrModels.optimizedPredictionOptions())
        guard let features = mel.featureValue(for: "melspectrogram_features")?.multiArrayValue else { return nil }
        let frames = features.shape.count == 4 ? features.shape[2].intValue
            : (mel.featureValue(for: "mel_length")?.multiArrayValue?[0].intValue ?? features.shape.last?.intValue ?? 0)
        guard frames > 0 else { return nil }
        let flag = try MLMultiArray(shape: [1, 1, 1, 1], dataType: .float16)
        flag[0] = 1
        let output = try await models.encoder.compatPrediction(
            from: MLDictionaryFeatureProvider(dictionary: [
                "melspectrogram_features": features, "mel_length": try length(frames), "input_1": flag,
            ]), options: AsrModels.optimizedPredictionOptions())
        guard let logits = output.featureValue(for: "ctc_head_raw_output")?.multiArrayValue
                ?? output.featureValue(for: "ctc_head_output")?.multiArrayValue else { return nil }
        return read(logits, samples: samples.count)
    }

    static func read(_ logits: MLMultiArray, samples: Int) -> Self? {
        let shape = logits.shape.map(\.intValue)
        guard shape.first == 1, shape.count == 3 || (shape.count == 4 && shape[2] == 1),
              samples > 0, samples <= ASRConstants.maxModelSamples else { return nil }
        let t = shape.count == 3 ? 1 : 3
        let v = shape.count == 3 ? 2 : 1
        guard shape[t] > 0, shape[v] > 0 else { return nil }
        let step = Double(ASRConstants.maxModelSamples) / Double(shape[t])
        let count = min(shape[t], max(1, Int(ceil(Double(samples) / step))))
        return logits.withUnsafeBytes { bytes in
            let stride = logits.strides.map(\.intValue)
            let last = (count - 1) * stride[t] + (shape[v] - 1) * stride[v]
            func rows<T: BinaryFloatingPoint>(_ values: UnsafeBufferPointer<T>) -> Self? {
                guard stride[t] > 0, stride[v] > 0, last < values.count else { return nil }
                var result = [[Float]]()
                result.reserveCapacity(count)
                for frame in 0..<count {
                    var row = [Float](repeating: 0, count: shape[v])
                    let base = frame * stride[t]
                    for token in row.indices { row[token] = Float(values[base + token * stride[v]]) }
                    let peak = row.max()!
                    var sum: Float = 0
                    for value in row { sum += expf(value - peak) }
                    let scale = logf(sum)
                    for j in row.indices { row[j] = (row[j] - peak) - scale }
                    result.append(row)
                }
                return Self(logProbs: result, frameDuration: Double(samples) / Double(count) / Double(ASRConstants.sampleRate))
            }
            switch logits.dataType {
            case .float32: return rows(bytes.bindMemory(to: Float.self))
            case .float16: return rows(bytes.bindMemory(to: Float16.self))
            default: return nil
            }
        }
    }
}
