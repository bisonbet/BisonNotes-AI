import Combine
import Foundation
import os

enum MLXInterruption: String, LocalizedError {
    case foregroundRequired = "Summary paused. Reopen BisonNotes and retry to continue from saved progress."
    case gpuExpired = "Background GPU access ended. Retry in the foreground to continue from saved progress."
    case runtimeFailure = "The local model stopped unexpectedly. Retry in the foreground."
    case hot = "Device too warm. Let it cool before retrying the summary."
    case stalled = "The local model stopped responding. Retry with thinking off or choose a smaller model."
    case timedOut = "Local generation reached its time limit. Retry without thinking or choose a smaller model."
    case incomplete = "The local model did not finish its response. Retry without thinking or choose a smaller model."

    var errorDescription: String? { rawValue }

    // A foreground-only Metal failure must never start an automatic retry loop.
    func shouldResumeAutomatically(leftForeground: Bool) -> Bool {
        self == .hot || self == .foregroundRequired || (self == .gpuExpired && leftForeground)
    }

    static func checkTemperature(_ state: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState) throws {
        try MLXGPUAccess.current?.check()
        try Task.checkCancellation()
        if state == .serious || state == .critical { throw Self.hot }
    }
}

extension ProcessingJob {
    var usesLocalGPU: Bool { type.isSummarization && type.engineName == AIEngineType.mlxSwift.rawValue }

    var stoppedForHeat: Bool {
        canRetryLocalSummary && status.errorMessage == MLXInterruption.hot.rawValue
    }

    var isPausedLocalSummary: Bool {
        guard canRetryLocalSummary, let reason = status.errorMessage else { return false }
        return stoppedForHeat || reason == MLXInterruption.foregroundRequired.rawValue
            || reason == MLXInterruption.gpuExpired.rawValue
    }

    // Preserve the stored failure strings used to recognize jobs from previous builds.
    var pauseMessage: String? {
        guard isPausedLocalSummary else { return nil }
        if stoppedForHeat { return "Waiting for the device to cool." }
        return "Background GPU access is unavailable. Keep BisonNotes open to continue."
    }

    var canRetryLocalSummary: Bool {
        guard type.isSummarization, type.engineName == AIEngineType.mlxSwift.rawValue else { return false }
        guard case .failed(let reason) = status else { return false }
        return MLXInterruption(rawValue: reason) != nil
    }
}

struct MLXSummaryJob: Sendable {
    @TaskLocal static var current: MLXSummaryJob?
    let id: UUID
    var access = MLXGPUAccess()
    var skipThinking: Bool { UserDefaults.standard.bool(forKey: Self.key(id)) }

    static func key(_ id: UUID) -> String { "mlxRetryWithoutThinking.\(id.uuidString)" }

    static func setSkipThinking(_ disabled: Bool, for id: UUID) {
        if disabled {
            UserDefaults.standard.set(true, forKey: key(id))
        } else {
            UserDefaults.standard.removeObject(forKey: key(id))
        }
    }

    static func clear(_ id: UUID) {
        setSkipThinking(false, for: id)
        UserDefaults.standard.removeObject(forKey: MLXProcessingMode.jobKey(id))
        UserDefaults.standard.removeObject(forKey: "mlxCooling.\(id)")
        MLXSummaryCheckpoint.remove(id)
    }

    let report: @MainActor @Sendable (MLXProgress) -> Void
}

/// Keep one-second activity updates local to the progress labels, not every queue observer.
@MainActor
final class MLXProgressStore: ObservableObject {
    @Published var value: MLXProgress?
}

struct MLXProgress: Sendable {
    let model: String
    let stage: String
    let tokens: Int
    let tokensPerSecond: Double
    let elapsed: Int
    let thinking: Bool
    let fraction: Double

    var description: String {
        let rate = String(format: "%.1f", tokensPerSecond)
        let time = String(format: "%d:%02d", elapsed / 60, elapsed % 60)
        let activity = tokens == 0 ? "Preparing" : "\(tokens) tokens · \(rate) tokens/s"
        return "\(model) · \(stage)\n\(activity) · \(time)" + (thinking ? " · Thinking enabled" : "")
    }
}

struct MLXPass: Sendable {
    let part: Int
    let total: Int
    let thinking: Bool

    var stage: String?
    var structured = false

    var title: String {
        if let stage { return stage }
        if part > total { return "Combining summaries" }
        return total == 1 ? "Summarizing" : "Part \(part) of \(total)"
    }

    var fraction: Double {
        Double(part - 1) / Double(total == 1 ? 1 : total + 1)
    }
}

enum MLXTranscriptSplitter {
    /// Spread words evenly, then use token-aware subdivision only where necessary.
    static func sections(_ text: String, words: Int, limit: Int, count: (String) -> Int) -> [String] {
        let tokens = text.split(whereSeparator: { $0.isWhitespace })
        let total = max(1, (tokens.count + words - 1) / words)
        var start = text.startIndex
        var output: [String] = []
        for part in 1...total {
            var end = text.endIndex
            if part < total {
                let index = tokens.count * part / total
                let range = max(0, index - 40)..<min(tokens.count - 1, index + 40)
                let sentence = range.filter { tokens[$0].last.map { ".!?。！？".contains($0) } == true }
                    .min { abs($0 - index) < abs($1 - index) }
                end = tokens[sentence.map { $0 + 1 } ?? index].startIndex
            }
            output += split(String(text[start..<end]), limit: limit, count: count)
            start = end
        }
        return output
    }

    /// Prefer a nearby sentence ending. Keep every character, including whitespace,
    /// when splitting unpunctuated or multilingual transcripts.
    static func split(
        _ text: String, limit: Int, wordLimit: Int = .max, count: (String) -> Int
    ) -> [String] {
        guard text.count > 1, MLXNarrative.count(text) > wordLimit || count(text) > limit else { return [text] }
        let middle = text.index(text.startIndex, offsetBy: text.count / 2)
        let end = text.index(middle, offsetBy: min(240, text[middle...].count / 4))
        let window = text[middle..<end]
        let boundary = window.indices.first { index in
            text[index].isWhitespace && ".!?。！？".contains(text[text.index(before: index)])
        } ?? window.firstIndex(where: { $0.isWhitespace }) ?? middle
        return split(String(text[..<boundary]), limit: limit, wordLimit: wordLimit, count: count)
            + split(String(text[boundary...]), limit: limit, wordLimit: wordLimit, count: count)
    }
}

/// The token callback and watchdog must remain responsive while the model actor
/// is busy loading weights or preparing a long prompt.
final class MLXRunMonitor: Sendable {
    private struct State {
        var pass = MLXPass(part: 1, total: 1, thinking: false)
        var started = ContinuousClock.now
        var lastToken: ContinuousClock.Instant?
        var firstToken: ContinuousClock.Instant?
        var tokens = 0
        var warm = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let started = ContinuousClock.now
    private let model: String

    private let temperature: @Sendable () -> ProcessInfo.ThermalState

    init(
        model: String,
        temperature: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }
    ) {
        self.model = model
        self.temperature = temperature
    }

    var warm: Bool {
        state.withLock { $0.warm } || temperature() != .nominal
    }

    func begin(_ pass: MLXPass) async throws {
        try MLXInterruption.checkTemperature(temperature())
        state.withLock { value in
            value = State(pass: pass, warm: value.warm)
        }
        await publish()
    }

    func token() {
        state.withLock { value in
            let now = ContinuousClock.now
            value.tokens += 1
            value.firstToken = value.firstToken ?? now
            value.lastToken = now
        }
    }

    static func timeout(elapsed: Duration, idle: Duration?) -> MLXInterruption? {
        if elapsed >= .seconds(900) { return .timedOut }
        if let idle { return idle >= .seconds(60) ? .stalled : nil }
        return elapsed >= .seconds(180) ? .stalled : nil
    }

    func publish() async {
        let value = state.withLock { $0 }
        let duration = value.firstToken?.duration(to: value.lastToken ?? .now).components
        let seconds = duration.map { Double($0.seconds) + Double($0.attoseconds) / 1e18 } ?? 0
        let progress = MLXProgress(
            model: model, stage: value.pass.title, tokens: value.tokens,
            tokensPerSecond: seconds > 0 ? Double(value.tokens - 1) / seconds : 0,
            elapsed: Int(started.duration(to: .now).components.seconds),
            thinking: value.pass.thinking, fraction: value.pass.fraction
        )
        await MLXSummaryJob.current?.report(progress)
    }

    /// React immediately to OS notifications, with the watchdog poll as a backstop.
    private func watchThermals() async throws -> SummarizationResult {
        let changes = NotificationCenter.default.notifications(named: ProcessInfo.thermalStateDidChangeNotification)
            .map { [temperature] _ in temperature() }
        for await thermal in changes {
            AppLog.shared.summarization("[MLX] Thermal transition to \(thermal.rawValue)")
            if thermal != .nominal { state.withLock { $0.warm = true } }
            try MLXInterruption.checkTemperature(thermal)
        }
        throw CancellationError()
    }

    private func watch() async throws -> SummarizationResult {
        var previous: ProcessInfo.ThermalState?
        while true {
            try Task.checkCancellation()
            let thermal = temperature()
            let value = state.withLock { value in
                if thermal != .nominal { value.warm = true }
                return value
            }
            if thermal != previous {
                AppLog.shared.summarization("[MLX] Thermal state \(thermal.rawValue), \(value.pass.title)")
                previous = thermal
            }
            try MLXInterruption.checkTemperature(thermal)
            if let error = Self.timeout(
                elapsed: value.started.duration(to: .now), idle: value.lastToken?.duration(to: .now)
            ) { throw error }
            await publish()
            try await Task.sleep(for: .seconds(1))
        }
    }

    func run(_ work: @escaping @Sendable () async throws -> SummarizationResult) async throws -> SummarizationResult {
        try MLXInterruption.checkTemperature(temperature())
        return try await withThrowingTaskGroup(of: SummarizationResult.self) { group in
            group.addTask { try await self.watchThermals() }
            group.addTask { try await self.watch() }
            group.addTask { try await work() }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            try MLXInterruption.checkTemperature(temperature())
            return result
        }
    }
}

#if canImport(MLXLMCommon)
import MLXLMCommon

/// Count actual generated tokens, including private reasoning, without requesting
/// log probabilities or retaining reasoning text.
struct MLXTokenCounter: GenerationTransformer {
    let monitor: MLXRunMonitor

    func makeHandler(wrapping base: TextToolTokenLoopHandler) -> Handler {
        Handler(base: base, monitor: monitor)
    }

    struct Handler: TokenLoopHandler {
        var base: TextToolTokenLoopHandler
        let monitor: MLXRunMonitor
        var additionalStopTokenIDs: Set<Int> { base.additionalStopTokenIDs }
        var receivesStopTokens: Bool { base.receivesStopTokens }
        var canEndForSteering: Bool { base.canEndForSteering }

        mutating func onToken(
            _ token: Int, logProbabilities: DeferredTokenLogProbabilities?, emit: (sending Generation) -> Bool
        ) -> TokenLoopDisposition {
            if Task.isCancelled || MLXGPUAccess.current?.interruption != nil { return .cancelled }
            monitor.token()
            return base.onToken(token, logProbabilities: logProbabilities, emit: emit)
        }

        mutating func onStopToken(
            _ token: Int, logProbabilities: DeferredTokenLogProbabilities?, emit: (sending Generation) -> Bool
        ) -> TokenLoopDisposition {
            base.onStopToken(token, logProbabilities: logProbabilities, emit: emit)
        }

        mutating func onGenerationEnd(emit: (sending Generation) -> Bool) -> TokenLoopDisposition {
            base.onGenerationEnd(emit: emit)
        }

        func infoEvent(_ info: GenerateCompletionInfo) -> Generation { base.infoEvent(info) }
    }
}
#endif

/// Observe cooling while the process can run. Only an active app may start work.
/// Never credit an unobserved gap (for example, while suspended) as time at Fair.
struct MLXCoolingInterval {
    private var fairSince: ContinuousClock.Instant?
    private var previous: ContinuousClock.Instant?

    enum Visibility { case active, inactive, background }
    enum Action { case wait, notify, withdraw, resume }
    private var notified = false

    mutating func thermalChange() {
        fairSince = nil
    }

    mutating func action(
        visibility: Visibility, state: ProcessInfo.ThermalState, now: ContinuousClock.Instant = .now
    ) -> Action {
        let cool = ready(state: state, now: now)
        if notified && (!cool || visibility == .active) {
            notified = false
            return .withdraw
        }
        guard cool else { return .wait }
        if visibility == .active { return .resume }
        guard visibility == .background, !notified else { return .wait }
        notified = true
        return .notify
    }

    private mutating func ready(state: ProcessInfo.ThermalState, now: ContinuousClock.Instant) -> Bool {
        defer { previous = now }
        guard state == .fair else {
            fairSince = nil
            return state == .nominal
        }
        if let previous, previous.duration(to: now) > .seconds(3) { fairSince = nil }
        guard let fairSince else {
            fairSince = now
            return false
        }
        return fairSince.duration(to: now) > .seconds(30)
    }
}
