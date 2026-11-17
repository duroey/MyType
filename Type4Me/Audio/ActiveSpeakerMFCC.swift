import Accelerate
import Foundation

/// Reproduces the LR-ASD training MFCCs for one fixed PCM16 audio window.
///
/// This object reuses its DFT buffers and must be owned by one serial worker.
/// PCM magnitudes remain in Int16 units, matching python_speech_features rather
/// than normalized floating-point audio. No samples or features are persisted.
final class ActiveSpeakerMFCC {
    static let sampleRate = 16_000
    static let requiredSampleCount = ActiveSpeakerWindow.reference.sampleCount
    static let frameCount = ActiveSpeakerWindow.reference.audioFrameCount
    static let coefficientCount = 13

    enum Failure: Error, Equatable {
        case dftSetupUnavailable
        case invalidSampleCount(expected: Int, actual: Int)
        case nonFiniteFeature
    }

    /// Fixed preprocessing parameters used by the upstream pretrained model.
    private enum Configuration {
        static let dftLength = 512
        static let spectrumLength = dftLength / 2 + 1
        static let filterCount = 26
        static let preemphasis = 0.97
        static let cepstralLifter = 22.0
        static let energyFloor = Double.ulpOfOne
        static let melMultiplier = 2_595.0
        static let melFrequencyScale = 700.0
    }

    private struct MelFilter {
        let firstBin: Int
        let weights: [Double]
    }

    private let dftSetup: vDSP_DFT_SetupD
    private let filters: [MelFilter]
    private let cepstralWeights: [[Double]]
    private let window: ActiveSpeakerWindow
    let inputTiming: ActiveSpeakerInputTiming
    private let sampleCount: Int
    private var emphasized: [Double]
    private var inputReal = [Double](repeating: 0, count: Configuration.dftLength)
    private let inputImaginary = [Double](repeating: 0, count: Configuration.dftLength)
    private var outputReal = [Double](repeating: 0, count: Configuration.dftLength)
    private var outputImaginary = [Double](repeating: 0, count: Configuration.dftLength)
    private var power = [Double](repeating: 0, count: Configuration.spectrumLength)
    private var logFilterEnergies = [Double](repeating: 0, count: Configuration.filterCount)

    /// Prepares reusable transforms without opening an audio input or model.
    ///
    /// Args:
    ///   window: Explicit responsive or reference tensor contract.
    ///   inputTiming: Immutable source cadence; both supported windows fit the 512-point DFT.
    /// Throws:
    ///   Failure.dftSetupUnavailable if Accelerate cannot construct the fixed DFT.
    init(window: ActiveSpeakerWindow = .reference, inputTiming: ActiveSpeakerInputTiming = .standard25) throws {
        self.window = window
        self.inputTiming = inputTiming
        sampleCount = inputTiming.sampleCount(for: window)
        emphasized = [Double](repeating: 0, count: sampleCount)
        guard let setup = vDSP_DFT_zop_CreateSetupD(
            nil, vDSP_Length(Configuration.dftLength), .FORWARD
        ) else { throw Failure.dftSetupUnavailable }
        dftSetup = setup
        filters = Self.makeFilterbank()
        cepstralWeights = Self.makeCepstralWeights()
    }

    deinit { vDSP_DFT_DestroySetupD(dftSetup) }

    /// Converts a complete mono PCM16 window to its configured row-major MFCCs.
    ///
    /// Args:
    ///   samples: Exactly the configured cadence's contiguous 16 kHz samples in Int16 units.
    /// Returns:
    ///   Finite Float coefficients with log frame energy replacing coefficient zero.
    /// Throws:
    ///   Failure.invalidSampleCount for a partial or oversized window, or
    ///   Failure.nonFiniteFeature when an internal transform produces invalid data.
    func extract(_ samples: [Int16]) throws -> [Float] {
        guard samples.count == sampleCount else {
            throw Failure.invalidSampleCount(expected: sampleCount, actual: samples.count)
        }
        emphasized[0] = Double(samples[0])
        for index in 1..<sampleCount {
            emphasized[index] = Double(samples[index])
                - Configuration.preemphasis * Double(samples[index - 1])
        }

        var coefficients = [Float](repeating: 0, count: window.audioFrameCount * Self.coefficientCount)
        for frame in 0..<window.audioFrameCount {
            let firstSample = frame * inputTiming.audioFrameStep
            for offset in 0..<inputTiming.audioFrameLength {
                inputReal[offset] = emphasized[firstSample + offset]
            }
            // Cadence is immutable for this instance, so the DFT tail stays zero.
            // The rectangular 400/500-sample window is padded to 512, never truncated.
            executeDFT()
            var frameEnergy = 0.0
            for bin in 0..<Configuration.spectrumLength {
                let real = outputReal[bin]
                let imaginary = outputImaginary[bin]
                let value = (real * real + imaginary * imaginary) / Double(Configuration.dftLength)
                guard value.isFinite, value >= 0 else { throw Failure.nonFiniteFeature }
                power[bin] = value
                frameEnergy += value
            }

            for (index, filter) in filters.enumerated() {
                var energy = 0.0
                for (offset, weight) in filter.weights.enumerated() {
                    energy += power[filter.firstBin + offset] * weight
                }
                guard energy.isFinite, energy >= 0 else { throw Failure.nonFiniteFeature }
                logFilterEnergies[index] = log(energy == 0 ? Configuration.energyFloor : energy)
            }

            let outputOffset = frame * Self.coefficientCount
            coefficients[outputOffset] = try finiteFloat(log(
                frameEnergy == 0 ? Configuration.energyFloor : frameEnergy
            ))
            for coefficient in 1..<Self.coefficientCount {
                var value = 0.0
                for filter in 0..<Configuration.filterCount {
                    value += logFilterEnergies[filter] * cepstralWeights[coefficient][filter]
                }
                coefficients[outputOffset + coefficient] = try finiteFloat(value)
            }
        }
        return coefficients
    }

    /// Executes an unscaled complex DFT with a zero imaginary input.
    private func executeDFT() {
        inputReal.withUnsafeBufferPointer { real in
            inputImaginary.withUnsafeBufferPointer { imaginary in
                outputReal.withUnsafeMutableBufferPointer { resultReal in
                    outputImaginary.withUnsafeMutableBufferPointer { resultImaginary in
                        // Fixed nonempty arrays prove all four base addresses exist.
                        vDSP_DFT_ExecuteD(
                            dftSetup, real.baseAddress!, imaginary.baseAddress!,
                            resultReal.baseAddress!, resultImaginary.baseAddress!
                        )
                    }
                }
            }
        }
    }

    /// Checks the narrowing conversion before model input is constructed.
    ///
    /// Args:
    ///   value: One double-precision transformed coefficient.
    /// Returns:
    ///   Its finite Float representation.
    /// Throws:
    ///   Failure.nonFiniteFeature for a nonfinite or unrepresentable value.
    private func finiteFloat(_ value: Double) throws -> Float {
        guard value.isFinite, abs(value) <= Double(Float.greatestFiniteMagnitude) else {
            throw Failure.nonFiniteFeature
        }
        return Float(value)
    }

    /// Builds upstream-compatible triangular filters on integer FFT bins.
    ///
    /// Returns:
    ///   Twenty-six sparse filter rows with the same floor-based bin boundaries.
    private static func makeFilterbank() -> [MelFilter] {
        let highFrequency = Double(sampleRate) / 2
        let highMel = Configuration.melMultiplier
            * log10(1 + highFrequency / Configuration.melFrequencyScale)
        let boundaries = (0..<(Configuration.filterCount + 2)).map { index in
            let mel = highMel * Double(index) / Double(Configuration.filterCount + 1)
            let frequency = Configuration.melFrequencyScale
                * (pow(10, mel / Configuration.melMultiplier) - 1)
            return Int(floor(Double(Configuration.dftLength + 1) * frequency / Double(sampleRate)))
        }
        return (0..<Configuration.filterCount).map { index in
            let first = boundaries[index]
            let peak = boundaries[index + 1]
            let last = boundaries[index + 2]
            let weights = (first..<last).map { bin -> Double in
                if bin < peak { return Double(bin - first) / Double(peak - first) }
                return Double(last - bin) / Double(last - peak)
            }
            return MelFilter(firstBin: first, weights: weights)
        }
    }

    /// Combines the orthonormal DCT-II basis with the upstream cepstral lifter.
    ///
    /// Returns:
    ///   Thirteen coefficient rows over the twenty-six log filter energies.
    private static func makeCepstralWeights() -> [[Double]] {
        (0..<coefficientCount).map { coefficient in
            let scale = coefficient == 0
                ? sqrt(1 / Double(Configuration.filterCount))
                : sqrt(2 / Double(Configuration.filterCount))
            let lifter = 1 + Configuration.cepstralLifter / 2
                * sin(Double.pi * Double(coefficient) / Configuration.cepstralLifter)
            return (0..<Configuration.filterCount).map { filter in
                scale * lifter * cos(
                    Double.pi * (Double(filter) + 0.5) * Double(coefficient) / Double(Configuration.filterCount)
                )
            }
        }
    }
}
