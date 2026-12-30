#if os(macOS)
import AVFoundation

/// Streams microphone scratch files while removing delayed system-audio bleed.
enum MacMeetingEchoProcessor {
    static func suppressMeetingEchoInScratchFiles(
        _ microphoneURLs: [URL],
        referenceURL: URL,
        micStartOffset: TimeInterval
    ) async throws -> [URL] {
        try await Task.detached(priority: .utility) {
            let reference = try AVAudioFile(forReading: referenceURL)
            let refRate = reference.processingFormat.sampleRate
            var timelineSeconds = 0.0
            var microphoneHistory: [[Float]] = []
            var outputs: [URL] = []
            do {
                for sourceURL in microphoneURLs {
                    microphoneHistory = []
                    let input = try AVAudioFile(forReading: sourceURL)
                    let format = input.processingFormat
                    let channels = format.channelCount
                    guard let outputFormat = AVAudioFormat(
                        commonFormat: .pcmFormatFloat32,
                        sampleRate: format.sampleRate,
                        channels: channels,
                        interleaved: false
                    ) else {
                        throw makeError(-21, "Could not prepare streaming microphone format.")
                    }
                    let tempURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("mac_meeting_mic_clean_\(UUID().uuidString).caf")
                    let output = try AVAudioFile(
                        forWriting: tempURL,
                        settings: outputFormat.settings,
                        commonFormat: .pcmFormatFloat32,
                        interleaved: false
                    )
                    outputs.append(tempURL)
                    let chunkFrames = AVAudioFrameCount(max(1, format.sampleRate * 2))
                    let maxDelay = Int(format.sampleRate * 0.25)
                    while input.framePosition < input.length {
                        let count = AVAudioFrameCount(min(Int64(chunkFrames), input.length - input.framePosition))
                        guard count > 0,
                              let micBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
                              let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: count),
                              let micChannels = micBuffer.floatChannelData,
                              let outputChannels = outputBuffer.floatChannelData else {
                            throw makeError(-20, "Could not allocate streaming microphone audio.")
                        }
                        try input.read(into: micBuffer, frameCount: count)
                        let frames = Int(micBuffer.frameLength)
                        guard frames > 0 else {
                            throw makeError(-22, "Microphone audio ended unexpectedly while streaming.")
                        }
                        let alignedReference = Int64(((micStartOffset + timelineSeconds) * refRate).rounded())
                        let historyCount = microphoneHistory.first?.count ?? 0
                        let referenceLead = Int64((Double(historyCount) * refRate / format.sampleRate).rounded())
                        let referenceStart = max(0, alignedReference - referenceLead)
                        let referenceFrames = Int64(
                            ceil(Double(historyCount + frames + maxDelay) * refRate / format.sampleRate)
                        ) + 2
                        let monoReference = try readMonoReference(
                            reference,
                            startingAt: referenceStart,
                            frameCount: referenceFrames
                        )
                        let resampledReference = resampleLinear(
                            monoReference,
                            from: refRate,
                            to: format.sampleRate
                        )
                        var nextHistory: [[Float]] = []
                        for channel in 0..<Int(channels) {
                            let microphone = Array(UnsafeBufferPointer(start: micChannels[channel], count: frames))
                            let history = channel < microphoneHistory.count ? microphoneHistory[channel] : []
                            let window = history + microphone
                            let referenceCount = min(resampledReference.count, window.count + maxDelay)
                            let channelReference = Array(resampledReference.prefix(referenceCount))
                            let result = DelayedEchoSuppressor.suppress(
                                microphone: window,
                                reference: channelReference,
                                maximumDelaySamples: maxDelay
                            )
                            for frame in 0..<frames {
                                outputChannels[channel][frame] = result.samples[history.count + frame]
                            }
                            nextHistory.append(Array(window.suffix(maxDelay)))
                        }
                        microphoneHistory = nextHistory
                        outputBuffer.frameLength = AVAudioFrameCount(frames)
                        try output.write(from: outputBuffer)
                        timelineSeconds += Double(frames) / format.sampleRate
                    }
                    AppFileProtection.apply(to: tempURL)
                }
                return outputs
            } catch {
                for url in outputs {
                    try? FileManager.default.removeItem(at: url)
                }
                throw error
            }
        }.value
    }

    private static func readMonoReference(
        _ reference: AVAudioFile,
        startingAt frame: Int64,
        frameCount: Int64
    ) throws -> [Float] {
        guard frame < reference.length else { return [] }
        reference.framePosition = AVAudioFramePosition(frame)
        let count = AVAudioFrameCount(min(frameCount, Int64(reference.length) - frame))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: reference.processingFormat, frameCapacity: count),
              let channels = buffer.floatChannelData else {
            throw makeError(-23, "Could not allocate system-audio reference buffer.")
        }
        try reference.read(into: buffer, frameCount: count)
        let channelCount = Int(reference.processingFormat.channelCount)
        return (0..<Int(buffer.frameLength)).map { sample in
            (0..<channelCount).reduce(Float.zero) { $0 + channels[$1][sample] } / Float(channelCount)
        }
    }

    private static func resampleLinear(_ samples: [Float], from sourceRate: Double, to targetRate: Double) -> [Float] {
        guard !samples.isEmpty else { return [] }
        let outputCount = Int(ceil(Double(samples.count) * targetRate / sourceRate))
        return (0..<outputCount).map { index in
            let position = Double(index) * sourceRate / targetRate
            let lowerIndex = min(Int(position), samples.count - 1)
            let upperIndex = min(lowerIndex + 1, samples.count - 1)
            let fraction = Float(position - Double(lowerIndex))
            return samples[lowerIndex] + (samples[upperIndex] - samples[lowerIndex]) * fraction
        }
    }

    private static func makeError(_ code: Int, _ description: String) -> NSError {
        NSError(
            domain: "AudioRecorderViewModel.Mac",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: description]
        )
    }
}
#endif
