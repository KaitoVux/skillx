import Foundation

/// Synchronizes a skill from one agent directory to one or more other agent directories
/// inside the same `ProjectWorkspace` using either portable `relativeSymlink`
/// (e.g. `../../.agents/skills/<name>`) or dereferenced `copy` mode (Red-Team S1 / S3 / F3).
public struct IntraProjectSyncOperation: Sendable {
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
        sourceAgentId: String,
        destinationAgentIds: [String],
        mode: ProjectSyncMode,
        workspace: ProjectWorkspace
    ) throws -> DryRunPlan {
        let fm = FileManager.default
        let projectRoot = RootPathValidator.canonicalize(workspace.resolvedRootURL(homeDirectory: paths.homeDirectory))
        let projectPrefix = projectRoot.path.hasSuffix("/") ? projectRoot.path : projectRoot.path + "/"
        let targetMap = Dictionary(uniqueKeysWithValues: workspace.agentTargets.map { ($0.id, $0) })

        guard let sourceTarget = targetMap[sourceAgentId] else {
            throw GuardError.sourceNotFound("Agent '\(sourceAgentId)' not found in project.")
        }
        let validatedSrcRel = try RootPathValidator.validateProjectRelativeSkillsPath(sourceTarget.relativeSkillsPath)
        let verifiedSrcRoot = try PreflightGuard.verifyProjectAgentRoot(
            projectRoot.appendingPathComponent(validatedSrcRel, isDirectory: true),
            inside: projectRoot
        )
        let sourceSlotURL = verifiedSrcRoot.appendingPathComponent(skillName.rawValue, isDirectory: true)
        try guardChecker.verifyDirectChild(sourceSlotURL, of: verifiedSrcRoot, skillName: skillName)

        let srcSnap = PreflightGuard.inspectPath(sourceSlotURL)
        guard srcSnap.exists else {
            throw GuardError.sourceNotFound(sourceSlotURL.path)
        }
        let canonicalSource = RootPathValidator.canonicalize(sourceSlotURL)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: canonicalSource.path, isDirectory: &isDir), isDir.boolValue else {
            throw GuardError.sourceNotFound(sourceSlotURL.path)
        }

        // In Relative Symlink mode, source MUST resolve strictly inside canonical projectRoot
        // (prevents creating a Git-portable symlink to an excluded Personal Symlink in ~/.skillx/library/ — Red-Team F3)
        if mode == .relativeSymlink {
            let canonicalLib = RootPathValidator.canonicalize(paths.libraryDirectory).path
            if canonicalSource.path.hasPrefix(canonicalLib + "/") || canonicalSource.path == canonicalLib {
                throw GuardError.personalSymlinkCannotBeRelativeSynced(skillName.rawValue)
            }
            guard canonicalSource.path.hasPrefix(projectPrefix) else {
                throw GuardError.pathOutsideAllowedBoundary(canonicalSource.path)
            }
        } else {
            try guardChecker.verifyNoEscapingInternalSymlinks(in: canonicalSource, skillName: skillName)
        }

        // Validate destination targets and reject self-sync / symlink cycles
        var destEntries: [(target: ProjectAgentTarget, rootURL: URL, destURL: URL, relPath: String, relLinkTarget: String?)] = []
        var candidatePaths: [URL] = [sourceSlotURL]

        let uniqueDestIds = Array(Set(destinationAgentIds)).sorted()
        for destId in uniqueDestIds where destId != sourceAgentId {
            guard let destTarget = targetMap[destId] else { continue }
            if mode == .relativeSymlink && !destTarget.supportsSymlinkMount {
                throw GuardError.agentDoesNotSupportSymlink(destId)
            }
            let validatedDestRel = try RootPathValidator.validateProjectRelativeSkillsPath(destTarget.relativeSkillsPath)
            let verifiedDestRoot = try PreflightGuard.verifyProjectAgentRoot(
                projectRoot.appendingPathComponent(validatedDestRel, isDirectory: true),
                inside: projectRoot
            )
            let destURL = verifiedDestRoot.appendingPathComponent(skillName.rawValue, isDirectory: true)
            try guardChecker.verifyDirectChild(destURL, of: verifiedDestRoot, skillName: skillName)

            // Cycle check: destination path cannot equal canonical source directory! (Red-Team F3)
            let destCanon = RootPathValidator.canonicalize(destURL)
            if destURL.standardizedFileURL.path == canonicalSource.path ||
               (!PreflightGuard.inspectPath(destURL).isSymlink && destCanon.path == canonicalSource.path) {
                throw GuardError.circularSymlinkSync("Destination '\(destTarget.displayName)' is the canonical source directory.")
            }

            let relLink: String? = (mode == .relativeSymlink)
                ? try PreflightGuard.computeRelativeSymlinkPath(from: destURL, to: canonicalSource, inside: projectRoot)
                : nil

            let relPath = destURL.path.hasPrefix(projectPrefix)
                ? String(destURL.path.dropFirst(projectPrefix.count))
                : "\(validatedDestRel)/\(skillName.rawValue)"

            destEntries.append((destTarget, verifiedDestRoot, destURL, relPath, relLink))
            candidatePaths.append(destURL)
        }

        try guardChecker.verifyMutableInProject(
            skillName: skillName,
            workspace: workspace,
            candidatePaths: candidatePaths
        )

        let repoInfo = GitProjectHelper.resolveRepository(for: projectRoot)
        let existingRels = destEntries.filter { PreflightGuard.inspectPath($0.destURL).exists }.map(\.relPath)
        let gitStates = repoInfo != nil
            ? GitProjectHelper.inspectGitStates(projectRoot: projectRoot, relativePaths: existingRels)
            : [:]

        let sourceManifest = driftAnalyzer.computeDirectoryManifest(at: canonicalSource)
        let sensitiveFiles = mode == .copy ? MoveToLibraryOperation.findSensitiveFiles(in: canonicalSource) : []

        var steps: [DryRunStep] = [
            DryRunStep(
                kind: .guardVerified,
                summary: "Verified '\(skillName.rawValue)' unprotected and zero symlink cycles inside '\(workspace.name)'."
            )
        ]
        var preconditions: [TargetMountPrecondition] = []
        var gitTrackedWarnings: [String] = []

        if !sensitiveFiles.isEmpty {
            steps.append(DryRunStep(
                kind: .secretWarning,
                summary: "Sensitive file(s) detected (\(sensitiveFiles.joined(separator: ", "))) will be copied to target agent folder(s)."
            ))
        }

        let timestamp = MoveToLibraryOperation.backupTimestampFormatter()
        let backupProjectSlug = "project-\(workspace.id.uuidString.prefix(8).lowercased())"

        for entry in destEntries {
            let snap = PreflightGuard.inspectPath(entry.destURL)
            let existingTree = (!snap.isSymlink && snap.exists)
                ? driftAnalyzer.computeDirectoryManifest(at: entry.destURL).treeHash
                : nil

            preconditions.append(TargetMountPrecondition(
                agentId: entry.target.id,
                targetPath: entry.destURL,
                expectedExists: snap.exists,
                expectedIsSymlink: snap.isSymlink,
                expectedSymlinkDestination: snap.symlinkDestination,
                expectedTreeHash: existingTree
            ))

            if snap.exists && gitStates[entry.relPath] == .tracked {
                gitTrackedWarnings.append(entry.relPath)
                steps.append(DryRunStep(
                    kind: .gitTrackedWarning,
                    summary: "'\(entry.relPath)' is tracked by Git; syncing will update tracked path."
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
                    sourcePath: entry.destURL,
                    destinationPath: backupDest
                ))
            } else if snap.exists && snap.isSymlink {
                steps.append(DryRunStep(
                    kind: .removeSymlink,
                    summary: "Unlink existing symlink at \(entry.relPath)",
                    sourcePath: entry.destURL
                ))
            }

            if mode == .relativeSymlink, let relLink = entry.relLinkTarget {
                steps.append(DryRunStep(
                    kind: .relativeSymlink,
                    summary: "Relative symlink \(entry.relPath) -> \(relLink)",
                    sourcePath: canonicalSource,
                    destinationPath: entry.destURL
                ))
            } else {
                steps.append(DryRunStep(
                    kind: .copy,
                    summary: "Copy \(sourceTarget.relativeSkillsPath)/\(skillName.rawValue) -> \(entry.relPath)",
                    sourcePath: canonicalSource,
                    destinationPath: entry.destURL
                ))
            }
        }

        return DryRunPlan(
            operationKind: .intraProjectSync,
            skillName: skillName,
            canonicalSourceURL: canonicalSource,
            expectedSourceTreeHash: sourceManifest.treeHash,
            targetAgentIds: destEntries.map { $0.target.id },
            preconditions: preconditions,
            steps: steps,
            sensitiveFiles: sensitiveFiles,
            scopeKey: workspace.scopeKey,
            projectSyncMode: mode,
            gitTrackedPaths: gitTrackedWarnings,
            sourceAgentId: sourceAgentId
        )
    }

    // MARK: - Execute (Atomic + LIFO Rollback)

    public func execute(
        _ plan: DryRunPlan,
        workspace: ProjectWorkspace,
        testFailureHook: (@Sendable () throws -> Void)? = nil
    ) throws {
        guard plan.operationKind == .intraProjectSync,
              let canonicalSource = plan.canonicalSourceURL,
              let mode = plan.projectSyncMode else {
            throw GuardError.staleDryRunPlan("Plan is not an IntraProjectSync plan.")
        }
        guard plan.scopeKey == workspace.scopeKey else {
            throw GuardError.staleDryRunPlan("Intra-project sync plan belongs to a different workspace.")
        }

        let fm = FileManager.default
        let projectRoot = RootPathValidator.canonicalize(workspace.resolvedRootURL(homeDirectory: paths.homeDirectory))
        let resolvedSource = RootPathValidator.canonicalize(canonicalSource)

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
            candidatePaths: [resolvedSource] + plan.preconditions.map(\.targetPath)
        )
        if mode == .copy {
            try guardChecker.verifyNoEscapingInternalSymlinks(in: resolvedSource, skillName: plan.skillName)
        }
        try guardChecker.verifyPlanFreshness(plan)
        try paths.ensureDirectories()

        let timestamp = MoveToLibraryOperation.backupTimestampFormatter()
        let backupProjectSlug = "project-\(workspace.id.uuidString.prefix(8).lowercased())"
        var undoActions: [() -> Void] = []

        do {
            for pre in plan.preconditions {
                let destURL = pre.targetPath
                let parentDir = destURL.deletingLastPathComponent()
                if !fm.fileExists(atPath: parentDir.path) {
                    try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                }
                _ = try PreflightGuard.verifyProjectAgentRoot(parentDir, inside: projectRoot)

                let currentSnap = PreflightGuard.inspectPath(destURL)
                if currentSnap.exists && !currentSnap.isSymlink {
                    let backupParent = paths.backupsDirectory
                        .appendingPathComponent(backupProjectSlug, isDirectory: true)
                        .appendingPathComponent(timestamp, isDirectory: true)
                        .appendingPathComponent(pre.agentId, isDirectory: true)
                    try fm.createDirectory(at: backupParent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backupParent.path)
                    let backupDest = backupParent.appendingPathComponent(plan.skillName.rawValue, isDirectory: true)
                    try fm.moveItem(at: destURL, to: backupDest)
                    undoActions.append {
                        let s = PreflightGuard.inspectPath(destURL)
                        if s.isSymlink {
                            try? PreflightGuard.unlinkSymlink(at: destURL)
                        } else if s.exists {
                            try? fm.removeItem(at: destURL)
                        }
                        try? fm.moveItem(at: backupDest, to: destURL)
                    }
                } else if currentSnap.exists && currentSnap.isSymlink {
                    let oldDest = currentSnap.symlinkDestination
                    try PreflightGuard.unlinkSymlink(at: destURL)
                    if let oldDest {
                        undoActions.append {
                            if PreflightGuard.inspectPath(destURL).isSymlink {
                                try? PreflightGuard.unlinkSymlink(at: destURL)
                            }
                            try? fm.createSymbolicLink(atPath: destURL.path, withDestinationPath: oldDest)
                        }
                    }
                }

                if let testFailureHook {
                    try testFailureHook()
                }

                switch mode {
                case .relativeSymlink:
                    let relTarget = try PreflightGuard.computeRelativeSymlinkPath(
                        from: destURL,
                        to: resolvedSource,
                        inside: projectRoot
                    )
                    try fm.createSymbolicLink(atPath: destURL.path, withDestinationPath: relTarget)
                    undoActions.append {
                        try? PreflightGuard.unlinkSymlink(at: destURL)
                    }

                case .copy:
                    let stagingURL = parentDir.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
                    defer { try? fm.removeItem(at: stagingURL) }
                    try MoveToLibraryOperation.copyDereferencedDirectory(from: resolvedSource, to: stagingURL)
                    try MoveToLibraryOperation.stripNestedGitMetadata(in: stagingURL)
                    try fm.moveItem(at: stagingURL, to: destURL)
                    undoActions.append {
                        try? fm.removeItem(at: destURL)
                    }
                }

                // Clean stale SkillX .git/info/exclude entry if replacing a Personal Symlink (Review #4)
                let projectPrefix = projectRoot.path.hasSuffix("/") ? projectRoot.path : projectRoot.path + "/"
                if currentSnap.isSymlink,
                   destURL.path.hasPrefix(projectPrefix),
                   GitProjectHelper.resolveRepository(for: projectRoot) != nil {
                    let relPath = String(destURL.path.dropFirst(projectPrefix.count))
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
        } catch {
            for action in undoActions.reversed() {
                action()
            }
            throw error
        }
    }
}
