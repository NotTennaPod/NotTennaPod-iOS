import Foundation

/// One server-sync background task's window (`BGAppRefreshTask` or `BGProcessingTask`): its work, its successor requests
/// and its completion, exactly once. iOS may suspend the app as soon as a task completes, so the successors (the next
/// refresh, and processing time while heavy work is unfinished) are submitted before the work starts, again before the task
/// completes, and in its expiration before it completes. A force-quit app (swiped away in the app switcher) gets no
/// background task at all until the person opens it again; everything is resumable, so the next launch continues.
@MainActor public final class ServerSyncBackgroundWindow {
    private let submit: @MainActor () -> Void
    private let complete: @MainActor (Bool) -> Void
    private var run: Task<Void, Never>?
    private var expire: (@MainActor () -> Void)?
    private var completed = false

    /// `submit` asks iOS for the successor tasks; `complete` completes the system task.
    public init(submit: @escaping @MainActor () -> Void, complete: @escaping @MainActor (Bool) -> Void) {
        self.submit = submit; self.complete = complete
    }

    /// Starts `work` (whether it completed its work). `stop` runs at expiration, before the successors are submitted: it
    /// stops the work cleanly (cancelling it is the window's own part).
    public func start(_ work: @escaping @MainActor () async -> Bool, stop: @escaping @MainActor () -> Void) {
        submit()
        expire = stop
        run = Task { @MainActor [weak self] in
            let done = await work()
            guard let self, !self.completed else { return }
            self.finish(success: done && !Task.isCancelled)
        }
    }

    /// The system ended the window: the work stops, the successors are submitted with what it left, and the task completes
    /// unsuccessfully.
    public func expired() {
        guard !completed else { return }
        run?.cancel()
        expire?()
        finish(success: false)
    }

    private func finish(success: Bool) {
        completed = true
        expire = nil
        submit()
        complete(success)
    }
}
