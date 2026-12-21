import Foundation

/// Swift `actor` serializing ALL filesystem and Git mutations across the main window
/// and MenuBarExtra, coordinating `FSEventsWatcher` pause/resume windows so SkillX
/// never self-triggers rescan storms (Red-Team F4/F10).
public actor OperationCoordinator {
    public let paths: SkillXPaths
    public let gitService: GitHistoryService
    private weak var watcher: FSEventsWatcher?

    public init(paths: SkillXPaths, watcher: FSEventsWatcher? = nil) {
        self.paths = paths
        self.gitService = GitHistoryService(paths: paths)
        self.watcher = watcher
    }

    public func attachWatcher(_ watcher: FSEventsWatcher?) {
        self.watcher = watcher
    }

    /// Executes an async mutating closure serially while pausing `FSEventsWatcher`
    /// to suppress self-triggered filesystem events.
    public func performMutation<T: Sendable>(
        _ body: @Sendable (SkillXPaths, GitHistoryService) async throws -> T
    ) async throws -> T {
        watcher?.pause()
        defer {
            watcher?.resume(emitCoalescedIfChanged: false)
        }
        return try await body(paths, gitService)
    }
}
