import Foundation
import Observation

/// Progress state of the initial sync (T047, FR-012 / spec US2 AS2).
///
/// Wraps `InitialSyncEngine.run` for the UI: the engine runs OFF the main
/// actor (FR-006 — a 10,000-row pull must never freeze the UI), and its
/// progress events are applied on the main actor in emission order. The
/// overall state plus the per-category counts (applied / total) drive the
/// `SyncProgressView` ("measurements: 4,200 / 10,000").
///
/// Resume semantics come from the engine's checkpoint (FR-012): starting a
/// run again picks up at the last fully applied page, so this model only
/// tracks ONE run at a time — `start` is a no-op while in progress.
@MainActor @Observable
final class SyncProgressViewModel {

    /// Overall sync state.
    enum State: Equatable, Sendable {
        case idle
        case inProgress
        case completed
        case failed
    }

    /// One per-category progress row (spec US2 AS2). `total` is 0 when the
    /// server count was not provided — the UI then shows a plain counter.
    struct CategoryProgress: Identifiable, Equatable, Sendable {
        let category: String
        /// Changes applied for this category in the current run (monotonic).
        var applied: Int64
        /// Expected change count for the category (0 = unknown).
        var total: Int64
        /// True once the engine reported the category's final page.
        var isComplete: Bool

        var id: String { category }
    }

    private(set) var state: State = .idle
    private(set) var categories: [CategoryProgress] = []

    private let engine: InitialSyncEngine
    @ObservationIgnored private var runTask: Task<Void, Never>?

    init(engine: InitialSyncEngine) {
        self.engine = engine
    }

    /// Starts (or resumes) the initial sync for `categories` in dependency
    /// order. No-op while a run is in progress (a second concurrent run would
    /// race on the checkpoints — resume happens via the checkpoint, FR-012).
    func start(categories: [String], totals: [String: Int64] = [:]) {
        guard state != .inProgress else { return }
        state = .inProgress

        let engine = self.engine
        runTask = Task { [weak self] in
            // The producer runs the engine off-main; this MainActor task
            // consumes its events in emission order (AsyncStream preserves it).
            let (events, continuation) = AsyncStream<EngineEvent>.makeStream()

            Task.detached { [engine] in
                do {
                    try await engine.run(categories: categories, totals: totals) { progress in
                        continuation.yield(.progress(progress))
                    }
                    continuation.yield(.finished)
                } catch {
                    continuation.yield(.failed)
                }
                continuation.finish()
            }

            for await event in events {
                self?.apply(event)
            }
        }
    }

    /// Stops tracking the current run. The engine itself is not interruptible
    /// mid-page — it finishes its current page, and the checkpoint makes a
    /// later re-run safe (FR-012).
    func cancel() {
        runTask?.cancel()
        runTask = nil
    }

    deinit {
        runTask?.cancel()
    }

    // MARK: - Event application (main actor)

    private enum EngineEvent: Sendable {
        case progress(SyncProgress)
        case finished
        case failed
    }

    private func apply(_ event: EngineEvent) {
        switch event {
        case .progress(let progress):
            update(progress)
        case .finished:
            state = .completed
        case .failed:
            state = .failed
        }
    }

    private func update(_ progress: SyncProgress) {
        if let index = categories.firstIndex(where: { $0.category == progress.category }) {
            // `applied` is monotonic within a category run — the max keeps the
            // row correct even if events were ever applied out of order.
            categories[index].applied = max(categories[index].applied, progress.applied)
            categories[index].total = max(categories[index].total, progress.total)
            categories[index].isComplete = categories[index].isComplete || progress.isComplete
        } else {
            categories.append(CategoryProgress(
                category: progress.category,
                applied: progress.applied,
                total: progress.total,
                isComplete: progress.isComplete))
        }
    }
}
