import Foundation
import Darwin

/// Safe Move-to-Library operation with Dry-Run plan, symlink dereferencing,
/// nested `.git` stripping, atomic staging, backup of real copies only,
/// full rollback undo log, and initial Git snapshot (Red-Team F1/F2/F3/F4/F5).
public struct MoveToLibraryOperation: Sendable {
    public let paths: SkillXPaths
    private let guardChecker: PreflightGuard
    private let driftAnalyzer: DriftAnalyzer

    public init(paths: SkillXPaths) {
        self.paths = paths
        self.guardChecker = PreflightGuard(paths: paths)
        self.driftAnalyzer = DriftAnalyzer()
    }

    // MARK: - Plan (Read-Only Dry-Run)

    public func plan(
        skillName: SkillName,
        canonicalSource: URL,
        targetAgentIds: [String],
        allTargets: [AgentTarget]
    ) throws -> DryRunPlan {
        let fm = FileManager.default
        let resolvedSource = RootPathValidator.canonicalize(canonicalSource)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedSource.path, isDirectory: &isDir), isDir.boolValue else {
            throw GuardError.sourceNotFound(canonicalSource.path)
        }

        // Validate targets and build candidate path list
        let targetMap = Dictionary(uniqueKeysWithValues: allTargets.map { ($0.id, $0) })
        var selectedTargets: [AgentTarget] = []
        var candidatePaths: [URL] = [canonicalSource, resolvedSource]

        for agentId in targetAgentIds {
            guard let target = targetMap[agentId] else { continue }
            guard target.supportsSymlinkMount else {
                throw GuardError.agentDoesNotSupportSymlink(agentId)
            }
            let rootURL = try paths.rootValidator.validate(rawPath: target.skillsPath)
            let mountURL = rootURL.appendingPathComponent(skillName.rawValue, isDirectory: true)
            try guardChecker.verifyDirectChild(mountURL, of: rootURL, skillName: skillName)
            selectedTargets.append(target)
            candidatePaths.append(mountURL)
        }

        // Fail-closed ownership & escaping internal symlink checks
        try guardChecker.verifyMutable(
            skillName: skillName,
            allTargets: allTargets,
            candidatePaths: candidatePaths
        )
        try guardChecker.verifyNoEscapingInternalSymlinks(in: resolvedSource, skillName: skillName)

        let sourceManifest = driftAnalyzer.computeDirectoryManifest(at: resolvedSource)
        let sensitiveFiles = Self.findSensitiveFiles(in: resolvedSource)
        let libraryDest = paths.libraryDirectory.appendingPathComponent(skillName.rawValue, isDirectory: true)

        var steps: [DryRunStep] = []
        var preconditions: [TargetMountPrecondition] = []

        // 1. Guard verification step
        steps.append(DryRunStep(
            kind: .guardVerified,
            summary: "Verified '\(skillName.rawValue)' is unprotected across all AgentKit & Skills CLI lockfiles."
        ))

        // 2. Secret warning step if sensitive files detected (Red-Team F1)
        if !sensitiveFiles.isEmpty {
            let list = sensitiveFiles.joined(separator: ", ")
            steps.append(DryRunStep(
                kind: .secretWarning,
                summary: "Sensitive file(s) detected (\(list)). Excluded from ~/.skillx/library/.git via .gitignore and kept locally with 0700 dir permissions."
            ))
        }

        // 3. Copy step (skip redundant copy if source is already the library directory)
        if RootPathValidator.canonicalize(libraryDest).path != resolvedSource.path {
            steps.append(DryRunStep(
                kind: .copy,
                summary: "Copy dereferenced source -> \(libraryDest.path) (stripping any nested .git metadata)",
                sourcePath: resolvedSource,
                destinationPath: libraryDest
            ))
        }

        let timestamp = Self.backupTimestampFormatter()

        // 4. Per-target backup & symlink steps
        for target in selectedTargets {
            let rootURL = try paths.rootValidator.validate(rawPath: target.skillsPath)
            let mountURL = rootURL.appendingPathComponent(skillName.rawValue, isDirectory: true)
            let snap = PreflightGuard.inspectPath(mountURL)
            let existingTreeHash = (!snap.isSymlink && snap.exists)
                ? driftAnalyzer.computeDirectoryManifest(at: mountURL).treeHash
                : nil

            preconditions.append(TargetMountPrecondition(
                agentId: target.id,
                targetPath: mountURL,
                expectedExists: snap.exists,
                expectedIsSymlink: snap.isSymlink,
                expectedSymlinkDestination: snap.symlinkDestination,
                expectedTreeHash: existingTreeHash
            ))

            if snap.exists && !snap.isSymlink {
                let backupDest = paths.backupsDirectory
                    .appendingPathComponent(timestamp, isDirectory: true)
                    .appendingPathComponent(target.id, isDirectory: true)
                    .appendingPathComponent(skillName.rawValue, isDirectory: true)
                steps.append(DryRunStep(
                    kind: .backup,
                    summary: "Backup existing real directory \(mountURL.path) -> \(backupDest.path)",
                    sourcePath: mountURL,
                    destinationPath: backupDest
                ))
            } else if snap.exists && snap.isSymlink {
                steps.append(DryRunStep(
                    kind: .removeSymlink,
                    summary: "Unlink existing symlink at \(mountURL.path)",
                    sourcePath: mountURL
                ))
            }

            steps.append(DryRunStep(
                kind: .symlink,
                summary: "Symlink \(mountURL.path) -> \(libraryDest.path)",
                sourcePath: libraryDest,
                destinationPath: mountURL
            ))
        }

        // 5. Git snapshot step
        steps.append(DryRunStep(
            kind: .gitCommit,
            summary: "Commit snapshot of '\(skillName.rawValue)' in ~/.skillx/library/.git (secrets excluded via .gitignore)"
        ))

        return DryRunPlan(
            operationKind: .moveToLibrary,
            skillName: skillName,
            canonicalSourceURL: resolvedSource,
            expectedSourceTreeHash: sourceManifest.treeHash,
            targetAgentIds: selectedTargets.map(\.id),
            preconditions: preconditions,
            steps: steps,
            sensitiveFiles: sensitiveFiles
        )
    }

    // MARK: - Execute (Atomic + Rollback Undo Log)

    public func execute(
        _ plan: DryRunPlan,
        allTargets: [AgentTarget],
        gitService: GitHistoryService,
        testFailureHook: (@Sendable () throws -> Void)? = nil
    ) async throws {
        guard plan.operationKind == .moveToLibrary,
              let canonicalSource = plan.canonicalSourceURL else {
            throw GuardError.staleDryRunPlan("Plan is not a MoveToLibrary plan.")
        }

        let fm = FileManager.default
        let resolvedSource = RootPathValidator.canonicalize(canonicalSource)

        // 1. Re-run full fail-closed PreflightGuard + plan freshness check right before execution (Red-Team F2/F3)
        let candidatePaths = [resolvedSource] + plan.preconditions.map(\.targetPath)
        try guardChecker.verifyMutable(
            skillName: plan.skillName,
            allTargets: allTargets,
            candidatePaths: candidatePaths
        )
        try guardChecker.verifyNoEscapingInternalSymlinks(in: resolvedSource, skillName: plan.skillName)
        try guardChecker.verifyPlanFreshness(plan)

        try paths.ensureDirectories()

        let libraryDest = paths.libraryDirectory.appendingPathComponent(plan.skillName.rawValue, isDirectory: true)
        let canonicalLibDest = RootPathValidator.canonicalize(libraryDest)

        // Undo log executed in LIFO order if any step fails mid-flight (Red-Team F3)
        var undoActions: [() -> Void] = []
        var tempPreviousLibraryBackup: URL?

        do {
            // 2. Stage dereferenced copy into ~/.skillx/library/.staging-<uuid> and swap atomically
            if canonicalLibDest.path != resolvedSource.path {
                let stagingURL = paths.libraryDirectory.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
                defer { try? fm.removeItem(at: stagingURL) }

                try Self.copyDereferencedDirectory(from: resolvedSource, to: stagingURL)
                try Self.stripNestedGitMetadata(in: stagingURL)

                if fm.fileExists(atPath: libraryDest.path) {
                    let prevHold = paths.libraryDirectory.appendingPathComponent(".prev-\(UUID().uuidString)", isDirectory: true)
                    try fm.moveItem(at: libraryDest, to: prevHold)
                    tempPreviousLibraryBackup = prevHold
                    undoActions.append {
                        try? fm.removeItem(at: libraryDest)
                        try? fm.moveItem(at: prevHold, to: libraryDest)
                    }
                    try fm.moveItem(at: stagingURL, to: libraryDest)
                } else {
                    try fm.moveItem(at: stagingURL, to: libraryDest)
                    undoActions.append {
                        try? fm.removeItem(at: libraryDest)
                    }
                }
            }

            // 3. Process each target mount (backup real copies only; unlink symlinks; mount new symlinks)
            let backupTimestamp = Self.backupTimestampFormatter()
            for pre in plan.preconditions {
                let mountURL = pre.targetPath
                let parentDir = mountURL.deletingLastPathComponent()
                if !fm.fileExists(atPath: parentDir.path) {
                    try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                }

                let currentSnap = PreflightGuard.inspectPath(mountURL)
                if currentSnap.exists && !currentSnap.isSymlink {
                    let backupParent = paths.backupsDirectory
                        .appendingPathComponent(backupTimestamp, isDirectory: true)
                        .appendingPathComponent(pre.agentId, isDirectory: true)
                    try fm.createDirectory(
                        at: backupParent,
                        withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backupParent.path)

                    let backupDest = backupParent.appendingPathComponent(plan.skillName.rawValue, isDirectory: true)
                    try fm.moveItem(at: mountURL, to: backupDest)
                    undoActions.append {
                        if PreflightGuard.inspectPath(mountURL).isSymlink {
                            try? PreflightGuard.unlinkSymlink(at: mountURL)
                        }
                        try? fm.moveItem(at: backupDest, to: mountURL)
                    }
                } else if currentSnap.exists && currentSnap.isSymlink {
                    let oldDest = currentSnap.symlinkDestination
                    try PreflightGuard.unlinkSymlink(at: mountURL)
                    if let oldDest {
                        undoActions.append {
                            if PreflightGuard.inspectPath(mountURL).isSymlink {
                                try? PreflightGuard.unlinkSymlink(at: mountURL)
                            }
                            try? fm.createSymbolicLink(atPath: mountURL.path, withDestinationPath: oldDest)
                        }
                    }
                }

                // Optional hook for testing mid-flight rollback
                if let testFailureHook {
                    try testFailureHook()
                }

                try fm.createSymbolicLink(atPath: mountURL.path, withDestinationPath: libraryDest.path)
                undoActions.append {
                    try? PreflightGuard.unlinkSymlink(at: mountURL)
                }
            }

            // Operation succeeded — discard previous library temp hold
            if let tempPreviousLibraryBackup {
                try? fm.removeItem(at: tempPreviousLibraryBackup)
            }
        } catch {
            // Execute undo log in reverse order
            for action in undoActions.reversed() {
                action()
            }
            if let tempPreviousLibraryBackup, fm.fileExists(atPath: tempPreviousLibraryBackup.path) {
                try? fm.removeItem(at: tempPreviousLibraryBackup)
            }
            throw error
        }

        // 4. Commit initial Git snapshot (propagates real Git errors when CLT is available — Review #16)
        if await gitService.isGitAvailable() {
            _ = try await gitService.saveSnapshot(
                skillName: plan.skillName,
                version: nil,
                message: "Move '\(plan.skillName.rawValue)' to SkillX Library"
            )
        }
    }

    // MARK: - Helpers

    /// Copies directory contents from an already-canonicalized source with visited `(st_dev, st_ino)`
    /// cycle detection so internal directory symlink loops cannot explode disk usage (Review #9).
    static func copyDereferencedDirectory(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let canonicalSourceRoot = RootPathValidator.canonicalize(source)
        let sourcePrefix = canonicalSourceRoot.path.hasSuffix("/")
            ? canonicalSourceRoot.path
            : canonicalSourceRoot.path + "/"
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        struct DirID: Hashable { let dev: dev_t; let ino: ino_t }
        var activeAncestors = Set<DirID>()

        func copyNode(src: URL, dst: URL, depth: Int) throws {
            guard depth <= DirectoryScanner.maxTreeDepth else { return }
            var srcStat = stat()
            guard stat(src.path, &srcStat) == 0 else { return }
            let dirID = DirID(dev: srcStat.st_dev, ino: srcStat.st_ino)
            guard activeAncestors.insert(dirID).inserted else { return }
            defer { activeAncestors.remove(dirID) }

            let items = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil, options: [])
            for item in items {
                let name = item.lastPathComponent
                if name == ".git" || name == ".gitmodules" || name == ".gitattributes" || name == ".DS_Store" {
                    continue
                }
                let childDst = dst.appendingPathComponent(name)
                var st = stat()
                guard lstat(item.path, &st) == 0 else { continue }
                let mode = st.st_mode & S_IFMT
                if mode == S_IFDIR {
                    try fm.createDirectory(at: childDst, withIntermediateDirectories: true)
                    try copyNode(src: item, dst: childDst, depth: depth + 1)
                } else if mode == S_IFLNK {
                    // Fail closed on hop exhaustion, unresolved symlinks, or targets escaping source root (Review C1)
                    let strict = RootPathValidator.canonicalizeStrict(item)
                    guard strict.fullyResolved,
                          strict.url.path == canonicalSourceRoot.path || strict.url.path.hasPrefix(sourcePrefix) else {
                        throw GuardError.escapingInternalSymlink(
                            skillName: canonicalSourceRoot.lastPathComponent,
                            relativePath: name
                        )
                    }
                    let target = strict.url
                    var tStat = stat()
                    guard lstat(target.path, &tStat) == 0 else { continue }
                    let targetMode = tStat.st_mode & S_IFMT
                    guard targetMode != S_IFLNK else {
                        throw GuardError.escapingInternalSymlink(
                            skillName: canonicalSourceRoot.lastPathComponent,
                            relativePath: name
                        )
                    }
                    if targetMode == S_IFDIR {
                        let targetID = DirID(dev: tStat.st_dev, ino: tStat.st_ino)
                        guard !activeAncestors.contains(targetID) else { continue }
                        try fm.createDirectory(at: childDst, withIntermediateDirectories: true)
                        try copyNode(src: target, dst: childDst, depth: depth + 1)
                    } else if targetMode == S_IFREG {
                        try fm.copyItem(at: target, to: childDst)
                    }
                } else if mode == S_IFREG {
                    try fm.copyItem(at: item, to: childDst)
                }
            }
        }

        try copyNode(src: canonicalSourceRoot, dst: destination, depth: 0)
    }

    static func stripNestedGitMetadata(in directory: URL) throws {
        let fm = FileManager.default
        let gitNames: Set<String> = [".git", ".gitmodules", ".gitattributes"]
        if let enumerator = fm.enumerator(at: directory, includingPropertiesForKeys: nil) {
            var toRemove: [URL] = []
            for case let url as URL in enumerator {
                if gitNames.contains(url.lastPathComponent) {
                    toRemove.append(url)
                    enumerator.skipDescendants()
                }
            }
            for url in toRemove {
                try? fm.removeItem(at: url)
            }
        }
    }

    static func findSensitiveFiles(in directory: URL) -> [String] {
        let fm = FileManager.default
        var found: [String] = []
        let canonicalRoot = RootPathValidator.canonicalize(directory)
        let prefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"

        if let enumerator = fm.enumerator(at: canonicalRoot, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator {
                let name = url.lastPathComponent
                if name == ".git" {
                    enumerator.skipDescendants()
                    continue
                }
                if DirectoryScanner.isSensitiveFileName(name) {
                    let rel = url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : name
                    found.append(rel)
                }
            }
        }
        return found.sorted()
    }

    static func backupTimestampFormatter() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let suffix = String(UUID().uuidString.prefix(8).lowercased())
        return "\(formatter.string(from: Date()))-\(suffix)"
    }
}
