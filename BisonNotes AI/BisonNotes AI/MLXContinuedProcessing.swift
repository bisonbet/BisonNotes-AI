import Foundation
#if os(iOS)
import BackgroundTasks
import UIKit
#endif

/// Owned by one foreground user action. Submission alone never grants GPU access.
@MainActor
final class MLXContinuedProcessing {
    let access = MLXGPUAccess()
    private(set) var running = false
    var enteredBackground = false
    #if os(iOS) && !targetEnvironment(macCatalyst)
    private var pending = false
    private var update: ((MLXProgress) -> Void)?
    private var complete: ((Bool) -> Void)?

    @available(iOS 26.0, *)
    private func accept(_ task: BGContinuedProcessingTask) {
        guard pending, PlatformApp.isActive, access.grant() else {
            task.setTaskCompleted(success: false)
            return
        }
        let access = self.access
        task.expirationHandler = Self.expiration(for: access)
        let progress = task.progress
        progress.totalUnitCount = 10_000
        progress.completedUnitCount = 1
        var lastLabel = ""
        var stageStart: Int64 = 0
        update = { value in
            if value.stage != lastLabel {
                lastLabel = value.stage
                stageStart = progress.completedUnitCount
            }
            let remaining = 9_999 - stageStart
            let ratio = Double(value.tokens) / (Double(value.tokens) + 1500)
            let units = stageStart + Int64(Double(remaining) * ratio)
            progress.completedUnitCount = max(progress.completedUnitCount, units)
            let rate = String(format: "%.1f", value.tokensPerSecond)
            let subtitle = "\(value.stage) · \(value.tokens) tokens · \(rate) tokens/s"
            task.updateTitle("Generating summary", subtitle: subtitle)
        }
        complete = { success in
            task.expirationHandler = nil
            if success { progress.completedUnitCount = progress.totalUnitCount }
            task.setTaskCompleted(success: success)
        }
        running = true
        pending = false
        AppLog.shared.backgroundProcessing("[MLX] Continued GPU task started")
    }

    // The OS can revoke permission on a non-main queue. Stop the worker immediately.
    nonisolated private static func expiration(for access: MLXGPUAccess) -> @Sendable () -> Void {
        { access.stop(.gpuExpired) }
    }

    @available(iOS 26.0, *)
    private func submit() async throws {
        guard BGTaskScheduler.supportedResources.contains(.gpu), let bundle = Bundle.main.bundleIdentifier else {
            AppLog.shared.backgroundProcessing("[MLX] Background GPU unsupported. Foreground only.")
            return
        }
        let identifier = "\(bundle).mlxsummary.\(UUID().uuidString)"
        let scheduler = BGTaskScheduler.shared
        guard scheduler.register(forTaskWithIdentifier: identifier, using: .main, launchHandler: { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, let continued = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.accept(continued)
            }
        }) else {
            AppLog.shared.backgroundProcessing("[MLX] GPU task registration declined. Foreground only.")
            return
        }
        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier, title: "Generating summary", subtitle: "Preparing on-device AI"
        )
        request.requiredResources = .gpu
        request.strategy = .fail
        pending = true
        defer {
            if pending {
                pending = false
                scheduler.cancel(taskRequestWithIdentifier: identifier)
            }
        }
        do {
            try scheduler.submit(request)
        } catch {
            let code = (error as NSError).code
            AppLog.shared.backgroundProcessing("[MLX] GPU task unavailable (\(code)). Foreground only.")
            return
        }
        // Bound the wait. A late launch is rejected and cannot start a second copy.
        for _ in 0..<100 where pending && PlatformApp.isActive {
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    #endif

    func start(userInitiated: Bool) async throws {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard PlatformApp.isActive else { throw MLXInterruption.foregroundRequired }
        if userInitiated, #available(iOS 26.0, *) { try await submit() }
        try access.check()
        guard running || PlatformApp.isActive else { throw MLXInterruption.foregroundRequired }
        #endif
    }

    func report(_ value: MLXProgress) {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        update?(value)
        #endif
    }

    func finish(success: Bool) {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        complete?(success && access.interruption == nil)
        complete = nil
        update = nil
        running = false
        #endif
    }
}
