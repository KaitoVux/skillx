import Foundation

/// Mounts or unmounts a `~/.skillx/library/<skill>` skill into a `ProjectWorkspace`'s
/// verified agent directories using the configured `ProjectMountMode` (`personalSymlink`
/// with optional worktree-safe `.git/info/exclude`, or dereferenced `repoCopy` for team Git commits).
public struct ProjectMountOperation: Sendable {
    public let paths: SkillXPaths
    private let guardChecker: PreflightGuard
    private let driftAnalyzer: DriftAnalyzer

    public init(paths: SkillXPaths) {
        self.paths = paths
        self.guardChecker = PreflightGuard(paths: paths)
        self.driftAnalyzer = DriftAnalyzer()
    }

    // MARK: - Plan Mount (Read-Only Dry-Run)

    public func planMount(
        skillName: SkillName,
        workspace: ProjectWorkspace,
        targetAgentIds: [String],
        mode: ProjectMountMode,
        autoGitExclude: Bool
    ) throws -> DryRunPlan {
        let fm = FileManager.default
        let librarySkillURL = paths.libraryDirectory.appendingPathComponent(skillName.rawValue, isDirectory: true)
        let resolvedLibrary = RootPathValidator.canonicalize(librarySkillURL)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedLibrary.path, isDirectory: &isDir), isDir.boolValue else {
            throw GuardError.sourceNotFound(librarySkillURL.path)
        }

        let projectRoot = RootPathValidator.canonicalize(workspace.resolvedRootURL(homeDirectory: paths.homeDirectory))
        let projectPrefix = projectRoot.path.hasSuffix("/") ? projectRoot.path : projectRoot.path + "/"
        let repoInfo = GitProjectHelper.resolveRepository(for: projectRoot)
        let isGitRepo = (repoInfo != nil)

        // Always verify library source has no escaping internal symlinks before copying into a user's repo (Red-Team S3)
        if mode == .repoCopy {
            try guardChecker.verifyNoEscapingInternalSymlinks(in: resolvedLibrary, skillName: skillName)
        }

        let targetMap = Dictionary(uniqueKeysWithValues: workspace.agentTargets.map { ($0.id, $0) })
        var selectedTargets: [(target: ProjectAgentTarget, rootURL: URL, mountURL: URL, relPath: String)] = []
        var candidatePaths: [URL] = []

        for agentId in targetAgentIds {
            guard let target = targetMap[agentId] else { continue }
            if mode == .personalSymlink && !target.supportsSymlinkMount {
                throw GuardError.agentDoesNotSupportSymlink(agentId)
            }
            let validatedRel = try RootPathValidator.validateProjectRelativeSkillsPath(target.relativeSkillsPath)
            let unresolvedRoot = projectRoot.appendingPathComponent(validatedRel, isDirectory: true)
            let verifiedRoot = try PreflightGuard.verifyProjectAgentRoot(unresolvedRoot, inside: projectRoot)
            let mountURL = verifiedRoot.appendingPathComponent(skillName.rawValue, isDirectory: true)
            try guardChecker.verifyDirectChild(mountURL, of: verifiedRoot, skillName: skillName)
            let mountRel = mountURL.path.hasPrefix(projectPrefix)
                ? String(mountURL.path.dropFirst(projectPrefix.count))
                : "\(validatedRel)/\(skillName.rawValue)"

            selectedTargets.append((target, verifiedRoot, mountURL, mountRel))
            candidatePaths.append(mountURL)
        }

        try guardChecker.verifyMutableInProject(
            skillName: skillName,
            workspace: workspace,
            candidatePaths: candidatePaths
        )

        let existingRelPaths = selectedTargets
            .filter { PreflightGuard.inspectPath($0.mountURL).exists }
            .map(\.relPath)
        let gitStates = isGitRepo
            ? GitProjectHelper.inspectGitStates(projectRoot: projectRoot, relativePaths: existingRelPaths)
            : [:]

        let sensitiveFiles = mode == .repoCopy ? MoveToLibraryOperation.findSensitiveFiles(in: resolvedLibrary) : []
        let libManifest = driftAnalyzer.computeDirectoryManifest(at: resolvedLibrary)

        var steps: [DryRunStep] = [
            DryRunStep(
                kind: .guardVerified,
                summary: "Verified '\(skillName.rawValue)' is unprotected in project lockfiles & agent roots stay inside '\(workspace.name)'."
            )
        ]
        var preconditions: [TargetMountPrecondition] = []
        var trackedWarnings: [String] = []

        if !sensitiveFiles.isEmpty {
            steps.append(DryRunStep(
                kind: .secretWarning,
                summary: "Sensitive file(s) detected (\(sensitiveFiles.joined(separator: ", "))). Copying into project repo may expose secrets if committed to Git."
            ))
        }

        let timestamp = MoveToLibraryOperation.backupTimestampFormatter()
        let backupProjectSlug = "project-\(workspace.id.uuidString.prefix(8).lowercased())"

        for entry in selectedTargets {
            let snap = PreflightGuard.inspectPath(entry.mountURL)
            let existingTree = (!snap.isSymlink && snap.exists)
                ? driftAnalyzer.computeDirectoryManifest(at: entry.mountURL).treeHash
                : nil

            preconditions.append(TargetMountPrecondition(
                agentId: entry.target.id,
                targetPath: entry.mountURL,
                expectedExists: snap.exists,
                expectedIsSymlink: snap.isSymlink,
                expectedSymlinkDestination: snap.symlinkDestination,
                expectedTreeHash: existingTree
            ))

            if snap.exists && gitStates[entry.relPath] == .tracked {
                trackedWarnings.append(entry.relPath)
                steps.append(DryRunStep(
                    kind: .gitTrackedWarning,
                    summary: "'\(entry.relPath)' is tracked by Git in '\(workspace.name)'. Replacing it will modify Git-tracked files."
                ))
            }

            if snap.exists && !snap.isSymlink {
                let backupDest = paths.backupsDirectory
                    .appendingPathComponent(backupProjectSlug, isDirectory: true)
                    .appendingPathComponent(timestamp, isDirectory: true)
                    .appendingPathComponent(entry.target.id, isDirectory: true)
                    .appendingPathComponent(skillName.rawValue, isDirectory: true)
                steps.append(DryRunStep(
                    kind: .backup,
                    summary: "Backup existing \(entry.relPath) -> \(backupDest.path)",
                    sourcePath: entry.mountURL,
                    destinationPath: backupDest
                ))
            } else if snap.exists && snap.isSymlink {
                steps.append(DryRunStep(
                    kind: .removeSymlink,
                    summary: "Unlink existing symlink at \(entry.relPath)",
                    sourcePath: entry.mountURL
                ))
            }

            switch mode {
            case .personalSymlink:
                steps.append(DryRunStep(
                    kind: .symlink,
                    summary: "Symlink \(entry.relPath) -> \(resolvedLibrary.path)",
                    sourcePath: resolvedLibrary,
                    destinationPath: entry.mountURL
                ))
                if isGitRepo && autoGitExclude {
                    steps.append(DryRunStep(
                        kind: .gitExcludeUpdate,
                        summary: "Add '/\(entry.relPath)' to <gitCommonDir>/info/exclude (SkillX block)"
                    ))
                }
            case .repoCopy:
                steps.append(DryRunStep(
                    kind: .copy,
                    summary: "Copy dereferenced library skill -> \(entry.relPath) (nested .git stripped)",
                    sourcePath: resolvedLibrary,
                    destinationPath: entry.mountURL
                ))
            }
        }

        return DryRunPlan(
            operationKind: .mountToProject,
            skillName: skillName,
            canonicalSourceURL: resolvedLibrary,
            expectedSourceTreeHash: libManifest.treeHash,
            targetAgentIds: selectedTargets.map { $0.target.id },
            preconditions: preconditions,
            steps: steps,
            sensitiveFiles: sensitiveFiles,
            scopeKey: workspace.scopeKey,
            projectMountMode: mode,
            autoGitExclude: isGitRepo && autoGitExclude,
            gitTrackedPaths: trackedWarnings
        )
    }

    // MARK: - Execute Mount (Atomic + LIFO Rollback)

    public func executeMount(
        _ plan: DryRunPlan,
        workspace: ProjectWorkspace,
        testFailureHook: (@Sendable () throws -> Void)? = nil
    ) throws {
        guard plan.operationKind == .mountToProject,
              let libraryURL = plan.canonicalSourceURL,
              let mode = plan.projectMountMode else {
            throw GuardError.staleDryRunPlan("Plan is not a ProjectMount plan.")
        }
        guard plan.scopeKey == workspace.scopeKey else {
            throw GuardError.staleDryRunPlan("Project mount plan belongs to a different workspace.")
        }

        let fm = FileManager.default
        let projectRoot = RootPathValidator.canonicalize(workspace.resolvedRootURL(homeDirectory: paths.homeDirectory))
        let projectPrefix = projectRoot.path.hasSuffix("/") ? projectRoot.path : projectRoot.path + "/"
        let resolvedLibrary = RootPathValidator.canonicalize(libraryURL)

        // Re-verify every target stays inside canonical projectRoot (Red-Team S1)
        for pre in plan.preconditions {
            let verifiedRoot = try PreflightGuard.verifyProjectAgentRoot(
                pre.targetPath.deletingLastPathComponent(),
                inside: projectRoot
            )
            try guardChecker.verifyDirectChild(pre.targetPath, of: verifiedRoot, skillName: plan.skillName)
        }

        try guardChecker.verifyMutableInProject(
            skillName: plan.skillName,
            workspace: workspace,
            candidatePaths: plan.preconditions.map(\.targetPath)
        )
        if mode == .repoCopy {
            try guardChecker.verifyNoEscapingInternalSymlinks(in: resolvedLibrary, skillName: plan.skillName)
        }
        try guardChecker.verifyPlanFreshness(plan)
        try paths.ensureDirectories()

        let timestamp = MoveToLibraryOperation.backupTimestampFormatter()
        let backupProjectSlug = "project-\(workspace.id.uuidString.prefix(8).lowercased())"
        var undoActions: [() -> Void] = []

        do {
            for pre in plan.preconditions {
                let mountURL = pre.targetPath
                let parentDir = mountURL.deletingLastPathComponent()
                if !fm.fileExists(atPath: parentDir.path) {
                    try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                }
                // Re-verify parentDir after creation
                _ = try PreflightGuard.verifyProjectAgentRoot(parentDir, inside: projectRoot)

                let currentSnap = PreflightGuard.inspectPath(mountURL)
                if currentSnap.exists && !currentSnap.isSymlink {
                    let backupParent = paths.backupsDirectory
                        .appendingPathComponent(backupProjectSlug, isDirectory: true)
                        .appendingPathComponent(timestamp, isDirectory: true)
                        .appendingPathComponent(pre.agentId, isDirectory: true)
                    try fm.createDirectory(at: backupParent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backupParent.path)
                    let backupDest = backupParent.appendingPathComponent(plan.skillName.rawValue, isDirectory: true)
                    try fm.moveItem(at: mountURL, to: backupDest)
                    undoActions.append {
                        let s = PreflightGuard.inspectPath(mountURL)
                        if s.isSymlink {
                            try? PreflightGuard.unlinkSymlink(at: mountURL)
                        } else if s.exists {
                            try? fm.removeItem(at: mountURL)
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

                if let testFailureHook {
                    try testFailureHook()
                }

                let relPath = mountURL.path.hasPrefix(projectPrefix)
                    ? String(mountURL.path.dropFirst(projectPrefix.count))
                    : mountURL.lastPathComponent

                switch mode {
                case .personalSymlink:
                    try fm.createSymbolicLink(atPath: mountURL.path, withDestinationPath: resolvedLibrary.path)
                    undoActions.append {
                        try? PreflightGuard.unlinkSymlink(at: mountURL)
                    }
                    if plan.autoGitExclude {
                        let previouslyManaged = GitProjectHelper.managedExcludeEntries(projectRoot: projectRoot)
                        try GitProjectHelper.syncExcludeEntry(
                            projectRoot: projectRoot,
                            projectRelativePath: relPath,
                            present: true
                        )
                        let expectedPattern = "/" + relPath
                        if !previouslyManaged.contains(where: { $0.hasSuffix(expectedPattern) }) {
                            undoActions.append {
                                try? GitProjectHelper.syncExcludeEntry(
                                    projectRoot: projectRoot,
                                    projectRelativePath: relPath,
                                    present: false
                                )
                            }
                        }
                    }

                case .repoCopy:
                    let stagingURL = parentDir.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
                    defer { try? fm.removeItem(at: stagingURL) }
                    try MoveToLibraryOperation.copyDereferencedDirectory(from: resolvedLibrary, to: stagingURL)
                    try MoveToLibraryOperation.stripNestedGitMetadata(in: stagingURL)
                    try fm.moveItem(at: stagingURL, to: mountURL)
                    undoActions.append {
                        try? fm.removeItem(at: mountURL)
                    }
                    // Clean stale SkillX exclude entry when upgrading Personal Symlink -> Team Repo Copy (Review #4)
                    if currentSnap.isSymlink, GitProjectHelper.resolveRepository(for: projectRoot) != nil {
                        let previouslyManaged = GitProjectHelper.managedExcludeEntries(projectRoot: projectRoot)
                        let expectedPattern = "/" + relPath
                        if previouslyManaged.contains(where: { $0.hasSuffix(expectedPattern) }) {
                            try? GitProjectHelper.syncExcludeEntry(
                                projectRoot: projectRoot,
                                projectRelativePath: relPath,
                                present: false
                            )
                            undoActions.append {
                                try? GitProjectHelper.syncExcludeEntry(
                                    projectRoot: projectRoot,
                                    projectRelativePath: relPath,
                                    present: true
                                )
                            }
                        }
                    }
                }
            }
        } catch {
            for action in undoActions.reversed() {
                action()
            }
            throw error
        }
    }

    // MARK: - Unmount Personal Library Symlink

    /// Unlinks a single SkillX Library symlink inside `workspace` and cleans its `.git/info/exclude` entry.
    /// Never removes real repo directories or unrelated symlinks.
    public func unmountPersonalSymlink(
        skillName: SkillName,
        target: ProjectAgentTarget,
        workspace: ProjectWorkspace
    ) throws -> MountOutcome {
        let projectRoot = RootPathValidator.canonicalize(workspace.resolvedRootURL(homeDirectory: paths.homeDirectory))
        let projectPrefix = projectRoot.path.hasSuffix("/") ? projectRoot.path : projectRoot.path + "/"
        let validatedRel = try RootPathValidator.validateProjectRelativeSkillsPath(target.relativeSkillsPath)
        let unresolvedRoot = projectRoot.appendingPathComponent(validatedRel, isDirectory: true)
        let verifiedRoot = try PreflightGuard.verifyProjectAgentRoot(unresolvedRoot, inside: projectRoot)
        let mountURL = verifiedRoot.appendingPathComponent(skillName.rawValue, isDirectory: true)
        try guardChecker.verifyDirectChild(mountURL, of: verifiedRoot, skillName: skillName)
        try guardChecker.verifyMutableInProject(
            skillName: skillName,
            workspace: workspace,
            candidatePaths: [mountURL]
        )

        let snap = PreflightGuard.inspectPath(mountURL)
        guard snap.exists else { return .alreadyInDesiredState }
        guard snap.isSymlink else { return .conflictWithLocalCopy(mountURL) }

        let librarySkillURL = paths.libraryDirectory.appendingPathComponent(skillName.rawValue, isDirectory: true)
        let canonLib = RootPathValidator.canonicalize(librarySkillURL).path
        let resolved = RootPathValidator.canonicalize(mountURL).path
        guard resolved == canonLib else {
            return .conflictWithLocalCopy(mountURL)
        }

        try PreflightGuard.unlinkSymlink(at: mountURL)
        if GitProjectHelper.resolveRepository(for: projectRoot) != nil {
            let relPath = mountURL.path.hasPrefix(projectPrefix)
                ? String(mountURL.path.dropFirst(projectPrefix.count))
                : "\(validatedRel)/\(skillName.rawValue)"
            try? GitProjectHelper.syncExcludeEntry(
                projectRoot: projectRoot,
                projectRelativePath: relPath,
                present: false
            )
        }
        return .unmounted(mountURL)
    }
}
