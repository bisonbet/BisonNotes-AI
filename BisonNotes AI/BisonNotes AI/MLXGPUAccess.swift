import Foundation
import os
#if os(iOS)
import UIKit
#if canImport(MLX)
import MLX
#endif
#endif

/// One lease per attempt. Revocation is permanent, even if the app becomes active again.
final class MLXGPUAccess: Sendable {
    @TaskLocal static var current: MLXGPUAccess?

    private struct State {
        var granted = false
        var interruption: MLXInterruption?
        var cancel: (@Sendable () -> Void)?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    var interruption: MLXInterruption? { state.withLock { $0.interruption } }

    func grant() -> Bool {
        state.withLock {
            guard $0.interruption == nil, !$0.granted else { return false }
            $0.granted = true
            return true
        }
    }

    func stop(_ reason: MLXInterruption, unlessGranted: Bool = false) {
        let cancel = state.withLock { value -> (@Sendable () -> Void)? in
            guard value.interruption == nil, !(unlessGranted && value.granted) else { return nil }
            value.interruption = reason
            value.granted = false
            return value.cancel
        }
        // Cancellation can invoke callbacks synchronously. Never hold the lock here.
        cancel?()
    }

    func check() throws {
        if let interruption { throw interruption }
        try Task.checkCancellation()
    }

    /// The MLX C bridge can report failure from async_eval after the last app-side check.
    /// Latch the error, stop the producer and discard its output, including on normal stream EOF.
    func recordFailure(_ message: String) {
        let denied = message.contains("BackgroundExecutionNotPermitted")
            || message.contains("Insufficient Permission")
            || (message.localizedCaseInsensitiveContains("command buffer") && message.contains("background"))
        stop(denied ? .gpuExpired : .runtimeFailure)
    }

    #if os(iOS)
    @MainActor
    private func observeLifecycle() -> [NSObjectProtocol] {
        let observers = [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification]
            .map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.stop(.foregroundRequired, unlessGranted: true)
                }
            }
        if UIApplication.shared.applicationState != .active {
            stop(.foregroundRequired, unlessGranted: true)
        }
        return observers
    }
    #endif

    @MainActor
    func protect<Value: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        #if os(iOS)
        let observers = observeLifecycle()
        defer { observers.forEach { NotificationCenter.default.removeObserver($0) } }
        #endif
        try check()
        let worker = Task {
            try await Self.$current.withValue(self) {
                try self.check()
                #if os(iOS) && canImport(MLX)
                return try await MLX.withErrorHandler({ self.recordFailure($0) }, operation)
                #else
                return try await operation()
                #endif
            }
        }
        let stopped = state.withLock { value in
            value.cancel = { worker.cancel() }
            return value.interruption != nil
        }
        if stopped { worker.cancel() }
        defer { state.withLock { $0.cancel = nil } }
        let result = await withTaskCancellationHandler {
            await worker.result
        } onCancel: {
            worker.cancel()
        }
        try check()
        return try result.get()
    }
}
