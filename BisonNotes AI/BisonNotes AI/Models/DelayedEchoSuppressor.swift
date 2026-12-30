import Foundation

/// Conservative, offline suppression for microphone bleed from captured system audio.
/// The reference is the ScreenCaptureKit/system track; live capture routes are untouched.
enum DelayedEchoSuppressor {
    struct Result: Equatable {
        let samples: [Float]
        let estimatedDelay: Int?
        let correlation: Float
        let appliedGain: Float
    }

    /// Removes a delayed copy of the reference from the microphone. Positive lag
    /// means the echo appears later in the microphone: mic[i + lag] ~= ref[i].
    /// The full lag scan uses 128 distributed samples per candidate. The winning
    /// lag is then validated with up to 2,048 samples before cancellation.
    static func suppress(
        microphone: [Float],
        reference: [Float],
        maximumDelaySamples: Int,
        minimumCorrelation: Float = 0.55
    ) -> Result {
        guard microphone.count > 64, reference.count > 64, maximumDelaySamples >= 0 else {
            return Result(samples: microphone, estimatedDelay: nil, correlation: 0, appliedGain: 0)
        }
        let searchLimit = min(maximumDelaySamples, max(0, microphone.count - 64))
        let availableSamples = min(reference.count, microphone.count - searchLimit)
        let scanCount = min(128, availableSamples)
        let scanStride = max(1, (availableSamples - 1) / max(1, scanCount - 1))
        var bestDelay: Int?
        var bestCorrelation: Float = 0
        func correlation(at delay: Int, sampleCount: Int, stride: Int) -> Float? {
            let count = sampleCount
            guard count >= 64 else { return nil }
            // Center both windows so DC offset cannot produce a false match.
            var micMean: Double = 0
            var refMean: Double = 0
            for sampleIndex in 0..<count {
                let index = sampleIndex * stride
                micMean += Double(microphone[index + delay])
                refMean += Double(reference[index])
            }
            micMean /= Double(count)
            refMean /= Double(count)
            var cross: Double = 0
            var micEnergy: Double = 0
            var refEnergy: Double = 0
            for sampleIndex in 0..<count {
                let index = sampleIndex * stride
                let microphoneSample = Double(microphone[index + delay]) - micMean
                let referenceSample = Double(reference[index]) - refMean
                cross += microphoneSample * referenceSample
                micEnergy += microphoneSample * microphoneSample
                refEnergy += referenceSample * referenceSample
            }
            guard refEnergy > 1e-12, micEnergy > 1e-12 else { return nil }
            return Float(abs(cross) / sqrt(micEnergy * refEnergy))
        }
        for delay in 0...searchLimit {
            if let correlation = correlation(at: delay, sampleCount: scanCount, stride: scanStride),
               correlation > bestCorrelation {
                bestCorrelation = correlation
                bestDelay = delay
            }
        }
        guard let candidateDelay = bestDelay else {
            return Result(samples: microphone, estimatedDelay: nil, correlation: 0, appliedGain: 0)
        }
        let validationCount = min(2_048, min(reference.count, microphone.count - candidateDelay))
        let validationStride = max(1, min(reference.count, microphone.count - candidateDelay) / validationCount)
        let validationScore = correlation(
            at: candidateDelay,
            sampleCount: validationCount,
            stride: validationStride
        )
        guard let validatedCorrelation = validationScore,
              validatedCorrelation >= minimumCorrelation else {
            return Result(
                samples: microphone,
                estimatedDelay: candidateDelay,
				correlation: validationScore ?? 0,
                appliedGain: 0
            )
        }
        let delay = candidateDelay
        bestCorrelation = validatedCorrelation

        let count = min(microphone.count - delay, reference.count)
        var cross: Double = 0
        var refEnergy: Double = 0
        for sampleIndex in 0..<count {
            cross += Double(microphone[sampleIndex + delay]) * Double(reference[sampleIndex])
            refEnergy += Double(reference[sampleIndex]) * Double(reference[sampleIndex])
        }
        guard refEnergy > 1e-12 else {
            return Result(samples: microphone, estimatedDelay: delay, correlation: bestCorrelation, appliedGain: 0)
        }
        // Cap cancellation so correlated near speech is not aggressively removed.
        let gain = Float(max(-0.8, min(0.8, cross / refEnergy)))
        var output = microphone
        for sampleIndex in 0..<count {
            output[sampleIndex + delay] -= gain * reference[sampleIndex]
        }
        return Result(samples: output, estimatedDelay: delay, correlation: bestCorrelation, appliedGain: gain)
    }
}
