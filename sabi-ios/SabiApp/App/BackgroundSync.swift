import BackgroundTasks
import Foundation

/// T061 (R9): opportunistic background refresh via `BGAppRefreshTask`.
///
/// The system decides when — and whether — to run the task; it may never.
/// All FR-016 triggers remain valid in the foreground, so a missing or
/// expired background run never delays data: degradation to foreground
/// triggers is graceful by construction. The bounded work is exactly ONE
/// sync cycle (`SyncEngine.runOnce`) — no retry backoff, because the system
/// does not keep the process alive for it (R9); checkpoints make the next
/// run resume exactly where this one stopped (FR-012).
enum BackgroundSync {

    /// The permitted identifier — MUST stay in sync with the
    /// `BGTaskSchedulerPermittedIdentifiers` entry in Info.plist.
    static let taskIdentifier = "de.bluewhale.sabi.backgroundsync"

    /// Registers the launch handler (once, at boot). Registration failure is
    /// non-fatal — e.g. the simulator or a device without background refresh
    /// — and the app simply stays on foreground triggers (R9).
    static func register(engine: SyncEngine) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { [engine] task in
            // BGTask is not Sendable, but the system invokes its handlers on
            // arbitrary queues — its methods are callable from any context.
            // The box makes that documented behavior visible to Swift 6.
            let taskBox = TaskBox(task)
            // The handler runs on a background queue with a bounded budget.
            let work = Task {
                let ok = await perform(engine: engine)
                guard !Task.isCancelled else { return }   // expired: the system owns this task now
                taskBox.task.setTaskCompleted(success: ok)
            }
            // The system may expire the task mid-run: cancel the work so it
            // releases its resources (FR-012: the checkpoint makes the next
            // run resume where this one stopped).
            task.expirationHandler = { work.cancel() }
        }
    }

    /// Submits a request so the system MAY run the task while the app is
    /// backgrounded. The earliest begin date keeps foreground sync first
    /// priority; submission failure (too many pending requests, no network)
    /// is non-fatal — the next background transition resubmits (R9).
    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Non-fatal by design (R9): foreground triggers keep the data fresh.
        }
    }

    /// The bounded background work: exactly one sync cycle, no retry.
    private static func perform(engine: SyncEngine) async -> Bool {
        await engine.runOnce()
    }

    /// Sendable box around the non-Sendable `BGTask`. The conformance is
    /// unchecked because BGTask is an Objective-C class whose methods the
    /// system itself invokes from arbitrary queues (launch handler,
    /// expiration handler) — concurrent access is by design.
    private final class TaskBox: @unchecked Sendable {
        let task: BGTask

        init(_ task: BGTask) {
            self.task = task
        }
    }
}
