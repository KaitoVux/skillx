import Foundation

/// Non-destructively promotes (copies) a project-scope skill into `~/.skillx/library/<skill>`
/// and commits a Git snapshot in the library, leaving all project repository files 100% untouched.
/// Enforces escaping-symlink checks, global ownership guard, and `libraryDest` TOCTOU preconditions (Red-Team S3).
public struct PromoteToLibraryOperation: Sendable {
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
        sourceURL: URL,
        workspace: ProjectWorkspace,
        allGlobalTargets: [AgentTarget]
    ) throws -> DryRunPlan {
        let fm = FileManager.default
        let projectRoot = RootPathValidator.canonicalize(workspace.resolvedRootURL(homeDirectory: paths.homeDirectory))
        let projectPrefix = projectRoot.path.hasSuffix("/") ? projectRoot.path : projectRoot.path + "/"

        let resolvedSource = RootPathValidator.canonicalize(sourceURL)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedSource.path, isDirectory: &isDir), isDir.boolValue else {
            throw GuardError.sourceNotFound(sourceURL.path)
        }
        guard resolvedSource.path.hasPrefix(projectPrefix) else {
            throw GuardError.pathOutsideAllowedBoundary(sourceURL.path)
        }

        // Security: block escaping internal symlinks before reading/copying
        try guardChecker.verifyNoEscapingInternalSymlinks(in: resolvedSource, skillName: skillName)

        let libraryDest = paths.libraryDirectory.appendingPathComponent(skillName.rawValue, isDirectory: true)

        // Verify global library destination is mutable (blocks overwriting external/ak-protected global skills)
        try guardChecker.verifyMutable(
            skillName: skillName,
            allTargets: allGlobalTargets,
            candidatePaths: [libraryDest]
        )

        let sourceManifest = driftAnalyzer.computeDirectoryManifest(at: resolvedSource)
        let sensitiveFiles = MoveToLibraryOperation.findSensitiveFiles(in: resolvedSource)

        let libSnap = PreflightGuard.inspectPath(libraryDest)
        let libTreeHash = (!libSnap.isSymlink && libSnap.exists)
            ? driftAnalyzer.computeDirectoryManifest(at: libraryDest).treeHash
            : nil

        // Include libraryDest in preconditions so TOCTOU changes between preview & confirm fail closed (Red-Team S3)
        let libraryPrecondition = TargetMountPrecondition(
            agentId: SkillRecord.libraryAgentId,
            targetPath: libraryDest,
            expectedExists: libSnap.exists,
            expectedIsSymlink: libSnap.isSymlink,
            expectedSymlinkDestination: libSnap.symlinkDestination,
            expectedTreeHash: libTreeHash
        )

        var steps: [DryRunStep] = [
            DryRunStep(
                kind: .guardVerified,
                summary: "Verified global lockfiles are healthy and '\(skillName.rawValue)' has no escaping internal symlinks."
            )
        ]

        if !sensitiveFiles.isEmpty {
            steps.append(DryRunStep(
                kind: .secretWarning,
                summary: "Sensitive file(s) detected (\(sensitiveFiles.joined(separator: ", "))). Excluded from ~/.skillx/library/.git via .gitignore."
            ))
        }

        if libSnap.exists {
            steps.append(DryRunStep(
                kind: .backup,
                summary: "Replace existing ~/.skillx/library/\(skillName.rawValue) (previous version remains rollback-safe in library Git history)",
                sourcePath: libraryDest
            ))
        }

        steps.append(DryRunStep(
            kind: .copy,
            summary: "Copy dereferenced \(resolvedSource.path) -> \(libraryDest.path) (project files stay untouched)",
            sourcePath: resolvedSource,
            destinationPath: libraryDest
        ))

        steps.append(DryRunStep(
            kind: .gitCommit,
            summary: "Commit snapshot in ~/.skillx/library/.git (\"Promote '\(skillName.rawValue)' from \(workspace.name)\")"
        ))

        return DryRunPlan(
            operationKind: .promoteToLibrary,
            skillName: skillName,
            canonicalSourceURL: resolvedSource,
            expectedSourceTreeHash: sourceManifest.treeHash,
            targetAgentIds: [SkillRecord.libraryAgentId],
            preconditions: [libraryPrecondition],
            steps: steps,
            sensitiveFiles: sensitiveFiles,
            scopeKey: workspace.scopeKey,
            willOverwriteLibrary: libSnap.exists
        )
    }

    // MARK: - Execute (Atomic Staging Swap + LIFO Rollback + Git Snapshot)

    public func execute(
        _ plan: DryRunPlan,
        allGlobalTargets: [AgentTarget],
        gitService: GitHistoryService,
        sourceProjectName: String,
        testFailureHook: (@Sendable () throws -> Void)? = nil
    ) async throws {
        guard plan.operationKind == .promoteToLibrary,
              let canonicalSource = plan.canonicalSourceURL,
              let libPrecondition = plan.preconditions.first else {
            throw GuardError.staleDryRunPlan("Plan is not a PromoteToLibrary plan.")
        }

        let fm = FileManager.default
        let resolvedSource = RootPathValidator.canonicalize(canonicalSource)
        let libraryDest = libPrecondition.targetPath

        // Verify libraryDest is strictly a direct child of ~/.skillx/library/ matching skillName (Review #7)
        try guardChecker.verifyDirectChild(libraryDest, of: paths.libraryDirectory, skillName: plan.skillName)
        try guardChecker.verifyMutable(
            skillName: plan.skillName,
            allTargets: allGlobalTargets,
            candidatePaths: [libraryDest]
        )
        try guardChecker.verifyNoEscapingInternalSymlinks(in: resolvedSource, skillName: plan.skillName)
        try guardChecker.verifyPlanFreshness(plan)
        try paths.ensureDirectories()

        let stagingURL = paths.libraryDirectory.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: stagingURL) }

        var prevHold: URL?

        do {
            try MoveToLibraryOperation.copyDereferencedDirectory(from: resolvedSource, to: stagingURL)
            try MoveToLibraryOperation.stripNestedGitMetadata(in: stagingURL)

            // Use lstat-based inspectPath so broken symlinks at libraryDest are also safely swapped (Review #7)
            if PreflightGuard.inspectPath(libraryDest).exists {
                let hold = paths.libraryDirectory.appendingPathComponent(".prev-\(UUID().uuidString)", isDirectory: true)
                try fm.moveItem(at: libraryDest, to: hold)
                prevHold = hold
            }

            if let testFailureHook {
                try testFailureHook()
            }

            try fm.moveItem(at: stagingURL, to: libraryDest)

            if let prevHold {
                try? fm.removeItem(at: prevHold)
            }
        } catch {
            if let prevHold, fm.fileExists(atPath: prevHold.path) {
                try? fm.moveItem(at: prevHold, to: libraryDest)
            }
            throw error
        }

        if await gitService.isGitAvailable() {
            _ = try await gitService.saveSnapshot(
                skillName: plan.skillName,
                version: nil,
                message: "Promote '\(plan.skillName.rawValue)' from project '\(sourceProjectName)'"
            )
        }
    }
}
