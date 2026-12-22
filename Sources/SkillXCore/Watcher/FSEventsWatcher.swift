import Foundation
import CoreServices
import os

/// Weak-reference trampoline retained by `FSEventStreamContext` so callbacks can never
/// dereference a deallocated `FSEventsWatcher` (Review #2 UAF fix).
private final class WatcherCallbackBox: @unchecked Sendable {
    weak var watcher: FSEventsWatcher?
    init(_ watcher: FSEventsWatcher) {
        self.watcher = watcher
    }
}

/// CoreServices `FSEventStream` watcher with 300ms debounce, `/.git/` noise suppression,
/// `~/.agents/.skill-lock.json` monitoring, dynamic `updateWatchedPaths(_:)`,
/// pause/resume + cooldown self-trigger suppression, and memory-safe teardown (Red-Team F10, Review #2/#12).
public final class FSEventsWatcher: @unchecked Sendable {
    public struct EventBatch: Sendable {
        public let paths: [String]
        public let timestamp: Date

        public init(paths: [String], timestamp: Date = Date()) {
            self.paths = paths
            self.timestamp = timestamp
        }
    }

    public struct ProjectWatchFilter: Equatable, Sendable {
        public let canonicalProjectRoot: String
        public let allowedRelativePrefixes: [String]
        public let lockfileRelativePaths: [String]

        public init(
            canonicalProjectRoot: String,
            allowedRelativePrefixes: [String],
            lockfileRelativePaths: [String] = ["skills-lock.json", ".agentkit/state"]
        ) {
            let clean = canonicalProjectRoot.hasSuffix("/") && canonicalProjectRoot.count > 1
                ? String(canonicalProjectRoot.dropLast())
                : canonicalProjectRoot
            self.canonicalProjectRoot = clean
            self.allowedRelativePrefixes = allowedRelativePrefixes.map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }
            self.lockfileRelativePaths = lockfileRelativePaths.map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }
        }
    }

    private struct State {
        var stream: FSEventStreamRef?
        var watchedPaths: [String] = []
        var agentsDirCanonical: String?
        var projectFilter: ProjectWatchFilter?
        var pendingPaths: Set<String> = []
        var debounceWorkItem: DispatchWorkItem?
        var pauseCount: Int = 0
        var suppressUntil: Date = .distantPast
        var suppressedDuringPause: Bool = false
        var continuation: AsyncStream<EventBatch>.Continuation?
        var isStopped: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: State())
    private let queue = DispatchQueue(label: "dev.skillx.fsevents", qos: .utility)
    private let debounceInterval: TimeInterval

    public init(debounceInterval: TimeInterval = 0.30) {
        self.debounceInterval = debounceInterval
    }

    deinit {
        stop()
    }

    /// Starts watching `paths` and returns an `AsyncStream` of debounced event batches.
    public func start(
        watching paths: [URL],
        agentsDirectory: URL? = nil,
        projectFilter: ProjectWatchFilter? = nil
    ) -> AsyncStream<EventBatch> {
        stop()

        let normalized = Self.existingCanonicalPaths(from: paths)
        let agentsCanonical = agentsDirectory.map { RootPathValidator.canonicalize($0).path }

        return AsyncStream { continuation in
            self.lock.withLockUnchecked { state in
                state.isStopped = false
                state.watchedPaths = normalized
                state.agentsDirCanonical = agentsCanonical
                state.projectFilter = projectFilter
                state.continuation = continuation
            }
            continuation.onTermination = { [weak self] _ in
                self?.stop()
            }
            self.queue.async { [weak self] in
                self?.rebuildStreamOnQueue(paths: normalized)
            }
        }
    }

    /// Dynamically rebinds watched paths (serialized on `queue` to avoid start/stop races).
    public func updateWatchedPaths(_ paths: [URL], agentsDirectory: URL? = nil) {
        rebindScope(paths: paths, agentsDirectory: agentsDirectory, projectFilter: nil)
    }

    /// Atomically rebinds scope watch paths & filters, cancelling pending debounced events
    /// from the previous scope so stale events never leak across scope switches (Red-Team F4).
    public func rebindScope(
        paths: [URL],
        agentsDirectory: URL?,
        projectFilter: ProjectWatchFilter?
    ) {
        let normalized = Self.existingCanonicalPaths(from: paths)
        let agentsCanonical = agentsDirectory.map { RootPathValidator.canonicalize($0).path }
        let (shouldRebuild, oldWorkItem) = lock.withLockUnchecked { state -> (Bool, DispatchWorkItem?) in
            guard !state.isStopped else { return (false, nil) }
            let pending = state.debounceWorkItem
            state.debounceWorkItem = nil
            state.pendingPaths.removeAll()
            state.watchedPaths = normalized
            state.agentsDirCanonical = agentsCanonical
            state.projectFilter = projectFilter
            return (true, pending)
        }
        oldWorkItem?.cancel()
        if shouldRebuild {
            queue.async { [weak self] in
                self?.rebuildStreamOnQueue(paths: normalized)
            }
        }
    }

    /// Suppresses FSEvents emission while SkillX executes its own filesystem/Git mutations.
    public func pause() {
        lock.withLockUnchecked { state in
            state.pauseCount += 1
        }
    }

    /// Resumes FSEvents emission with a 350ms post-mutation cooldown window to absorb
    /// delayed kernel FSEvents (100ms stream latency) without triggering rescan storms (Review #12).
    public func resume(emitCoalescedIfChanged: Bool = false, cooldownSeconds: TimeInterval = 0.35) {
        let contToEmit = lock.withLockUnchecked { state -> AsyncStream<EventBatch>.Continuation? in
            if state.pauseCount > 0 {
                state.pauseCount -= 1
            }
            if state.pauseCount == 0 {
                state.suppressUntil = Date().addingTimeInterval(cooldownSeconds)
                if state.suppressedDuringPause {
                    state.suppressedDuringPause = false
                    return emitCoalescedIfChanged ? state.continuation : nil
                }
            }
            return nil
        }
        contToEmit?.yield(EventBatch(paths: []))
    }

    /// Stops and releases the underlying CoreServices `FSEventStream` cleanly.
    public func stop() {
        let tornDown = lock.withLockUnchecked { state -> (FSEventStreamRef?, DispatchWorkItem?, AsyncStream<EventBatch>.Continuation?) in
            state.isStopped = true
            let s = state.stream
            let w = state.debounceWorkItem
            let c = state.continuation
            state.stream = nil
            state.debounceWorkItem = nil
            state.pendingPaths.removeAll()
            state.continuation = nil
            return (s, w, c)
        }
        tornDown.1?.cancel()
        if let stream = tornDown.0 {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        tornDown.2?.finish()
    }

    // MARK: - Stream Lifecycle (Serialized on `queue`)

    private func rebuildStreamOnQueue(paths: [String]) {
        let oldStream = lock.withLockUnchecked { state -> FSEventStreamRef? in
            let s = state.stream
            state.stream = nil
            return s
        }
        if let oldStream {
            FSEventStreamStop(oldStream)
            FSEventStreamInvalidate(oldStream)
            FSEventStreamRelease(oldStream)
        }

        let stopped = lock.withLockUnchecked { $0.isStopped }
        guard !stopped, !paths.isEmpty else { return }

        let cfPaths = paths as CFArray
        let box = WatcherCallbackBox(self)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(box).toOpaque(),
            retain: { ptr in
                guard let ptr else { return nil }
                _ = Unmanaged<WatcherCallbackBox>.fromOpaque(ptr).retain()
                return UnsafeRawPointer(ptr)
            },
            release: { ptr in
                guard let ptr else { return }
                Unmanaged<WatcherCallbackBox>.fromOpaque(ptr).release()
            },
            copyDescription: nil
        )

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer
        )

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            fsEventsCallback,
            &context,
            cfPaths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.1,
            flags
        ) else {
            return
        }

        FSEventStreamSetDispatchQueue(stream, queue)
        let started = lock.withLockUnchecked { state -> Bool in
            guard !state.isStopped else { return false }
            guard FSEventStreamStart(stream) else { return false }
            // Assign state.stream ONLY after FSEventStreamStart succeeds (prevents double-free — Review #2)
            state.stream = stream
            return true
        }
        if !started {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    fileprivate func handleRawEvents(paths: [String]) {
        let now = Date()
        let hasRelevant = lock.withLockUnchecked { state -> Bool in
            if state.isStopped { return false }
            let relevant = paths.filter { path in
                Self.isRelevantEventPath(
                    path,
                    agentsDirCanonical: state.agentsDirCanonical,
                    projectFilter: state.projectFilter
                )
            }
            guard !relevant.isEmpty else { return false }
            if state.pauseCount > 0 || now < state.suppressUntil {
                state.suppressedDuringPause = true
                return false
            }
            for p in relevant {
                state.pendingPaths.insert(p)
            }
            return true
        }

        guard hasRelevant else { return }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let result = self.lock.withLockUnchecked { state -> ([String], AsyncStream<EventBatch>.Continuation?) in
                guard !state.isStopped, state.pauseCount == 0, Date() >= state.suppressUntil else {
                    state.pendingPaths.removeAll()
                    return ([], nil)
                }
                let collected = Array(state.pendingPaths).sorted()
                state.pendingPaths.removeAll()
                state.debounceWorkItem = nil
                return (collected, state.continuation)
            }
            if !result.0.isEmpty {
                result.1?.yield(EventBatch(paths: result.0))
            }
        }

        lock.withLockUnchecked { state in
            state.debounceWorkItem?.cancel()
            state.debounceWorkItem = workItem
        }
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: workItem)
    }

    // MARK: - Path Filtering (Red-Team F10)

    public static func isRelevantEventPath(
        _ path: String,
        agentsDirCanonical: String?,
        projectFilter: ProjectWatchFilter? = nil
    ) -> Bool {
        if path.contains("/.git/") || path.hasSuffix("/.git") {
            return false
        }
        if path.hasSuffix("/.DS_Store") || path.contains("/.staging-") {
            return false
        }
        if let projectFilter {
            let rootPrefix = projectFilter.canonicalProjectRoot + "/"
            if path == projectFilter.canonicalProjectRoot {
                return false
            }
            if path.hasPrefix(rootPrefix) {
                let rel = String(path.dropFirst(rootPrefix.count))
                for prefix in projectFilter.allowedRelativePrefixes {
                    if rel == prefix || rel.hasPrefix(prefix + "/") {
                        return true
                    }
                }
                for lockRel in projectFilter.lockfileRelativePaths {
                    if rel == lockRel || rel.hasPrefix(lockRel + "/") {
                        return true
                    }
                }
                return false
            }
        }
        if let agentsDir = agentsDirCanonical {
            let cleanAgents = agentsDir.hasSuffix("/") ? String(agentsDir.dropLast()) : agentsDir
            if path.hasPrefix(cleanAgents + "/") {
                let lockPath = cleanAgents + "/.skill-lock.json"
                let skillsPrefix = cleanAgents + "/skills"
                if path == lockPath || path == skillsPrefix || path.hasPrefix(skillsPrefix + "/") {
                    return true
                }
                return false
            }
        }
        return true
    }

    private static func existingCanonicalPaths(from urls: [URL]) -> [String] {
        let fm = FileManager.default
        var unique = Set<String>()
        var result: [String] = []
        for url in urls {
            let canon = RootPathValidator.canonicalize(url).path
            if fm.fileExists(atPath: canon), unique.insert(canon).inserted {
                result.append(canon)
            }
        }
        return result.sorted()
    }
}

private func fsEventsCallback(
    _ streamRef: ConstFSEventStreamRef,
    _ clientCallBackInfo: UnsafeMutableRawPointer?,
    _ numEvents: Int,
    _ eventPaths: UnsafeMutableRawPointer,
    _ eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    _ eventIds: UnsafePointer<FSEventStreamEventId>
) {
    guard let info = clientCallBackInfo else { return }
    let box = Unmanaged<WatcherCallbackBox>.fromOpaque(info).takeUnretainedValue()
    guard let watcher = box.watcher else { return }
    let cfArray = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
    let count = CFArrayGetCount(cfArray)
    var paths: [String] = []
    paths.reserveCapacity(count)
    for idx in 0..<count {
        let raw = CFArrayGetValueAtIndex(cfArray, idx)
        let cfStr = Unmanaged<CFString>.fromOpaque(raw!).takeUnretainedValue()
        paths.append(cfStr as String)
    }
    watcher.handleRawEvents(paths: paths)
}
