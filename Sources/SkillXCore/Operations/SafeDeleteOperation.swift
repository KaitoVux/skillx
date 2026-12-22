import Foundation

/// Safe Delete operation with Dry-Run preview, scanning ALL registered agent roots
/// (including disabled ones) so zero broken symlinks are left behind, moving real folders
/// to macOS Trash (`FileManager.trashItem`, injectable for tests), and committing removal in Git (Red-Team F1/F3).
public struct SafeDeleteOperation: Sendable {
    public typealias TrashHandler = @Sendable (URL) throws -> URL?

    public let paths: SkillXPaths
    public let trashHandler: TrashHandler
    private let guardChecker: PreflightGuard
    private let driftAnalyzer: DriftAnalyzer

    public init(
        paths: SkillXPaths,
        trashHandler: @escaping TrashHandler = Self.defaultTrashHandler
    ) {
        self.paths = paths
        self.trashHandler = trashHandler
        self.guardChecker = PreflightGuard(paths: paths)
        self.driftAnalyzer = DriftAnalyzer()
    }

    public static let defaultTrashHandler: TrashHandler = { url in
        var resultingURL: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resultingURL)
        return resultingURL as URL?
    }

    // MARK: - Plan (Read-Only Dry-Run)

    public func plan(
        skillName: SkillName,
        allTargets: [AgentTarget]
    ) throws -> DryRunPlan {
        let fm = FileManager.default
        let librarySkillURL = paths.libraryDirectory.appendingPathComponent(skillName.rawValue, isDirectory: true)
        let canonLib = RootPathValidator.canonicalize(librarySkillURL).path

        var candidatePaths: [URL] = []
        var preconditions: [TargetMountPrecondition] = []
        var steps: [DryRunStep] = []
        var sensitiveFiles: Set<String> = []
        var realDirsToTrash: [URL] = []
        var symlinksToUnlink: [URL] = []

        // 1. Check ~/.skillx/library/<skillName>
        let libSnap = PreflightGuard.inspectPath(librarySkillURL)
        if libSnap.exists {
            candidatePaths.append(librarySkillURL)
            let libTreeHash = libSnap.isSymlink ? nil : driftAnalyzer.computeDirectoryManifest(at: librarySkillURL).treeHash
            preconditions.append(TargetMountPrecondition(
                agentId: SkillRecord.libraryAgentId,
                targetPath: librarySkillURL,
                expectedExists: true,
                expectedIsSymlink: libSnap.isSymlink,
                expectedSymlinkDestination: libSnap.symlinkDestination,
                expectedTreeHash: libTreeHash
            ))
            if libSnap.isSymlink {
                symlinksToUnlink.append(librarySkillURL)
            } else {
                realDirsToTrash.append(librarySkillURL)
                sensitiveFiles.formUnion(Self.collectSensitiveFiles(in: librarySkillURL))
            }
        }

        // 2a. First pass: collect all direct `<root>/<skillName>` matches across ALL targets (including disabled ones!)
        var seenPaths = Set<String>()
        if libSnap.exists { seenPaths.insert(librarySkillURL.path) }

        for target in allTargets {
            guard let rootURL = try? paths.rootValidator.validate(rawPath: target.skillsPath) else {
                continue
            }
            guard fm.fileExists(atPath: rootURL.path) else { continue }

            let directURL = rootURL.appendingPathComponent(skillName.rawValue, isDirectory: true)
            let directSnap = PreflightGuard.inspectPath(directURL)
            if directSnap.exists && seenPaths.insert(directURL.path).inserted {
                candidatePaths.append(directURL)
                let treeHash = directSnap.isSymlink ? nil : driftAnalyzer.computeDirectoryManifest(at: directURL).treeHash
                preconditions.append(TargetMountPrecondition(
                    agentId: target.id,
                    targetPath: directURL,
                    expectedExists: true,
                    expectedIsSymlink: directSnap.isSymlink,
                    expectedSymlinkDestination: directSnap.symlinkDestination,
                    expectedTreeHash: treeHash
                ))
                if directSnap.isSymlink {
                    symlinksToUnlink.append(directURL)
                } else {
                    realDirsToTrash.append(directURL)
                    sensitiveFiles.formUnion(Self.collectSensitiveFiles(in: directURL))
                }
            }
        }

        // 2b. Second pass: find ANY symlink in ANY registered root pointing canonically to
        // `librarySkillURL` OR ANY `realDirsToTrash` so zero dangling symlinks remain (Review #8)
        var doomedCanonicalTargets = Set<String>([canonLib])
        for dir in realDirsToTrash {
            doomedCanonicalTargets.insert(RootPathValidator.canonicalize(dir).path)
        }

        for target in allTargets {
            guard let rootURL = try? paths.rootValidator.validate(rawPath: target.skillsPath),
                  fm.fileExists(atPath: rootURL.path),
                  let entries = try? fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil, options: []) else {
                continue
            }
            for entry in entries where !seenPaths.contains(entry.path) {
                let snap = PreflightGuard.inspectPath(entry)
                guard snap.exists && snap.isSymlink else { continue }
                let resolved = RootPathValidator.canonicalize(entry).path
                if doomedCanonicalTargets.contains(resolved), seenPaths.insert(entry.path).inserted {
                    candidatePaths.append(entry)
                    preconditions.append(TargetMountPrecondition(
                        agentId: target.id,
                        targetPath: entry,
                        expectedExists: true,
                        expectedIsSymlink: true,
                        expectedSymlinkDestination: snap.symlinkDestination
                    ))
                    symlinksToUnlink.append(entry)
                }
            }
        }

        // 3. Fail-closed PreflightGuard verification across all candidate paths + reverse symlinks
        try guardChecker.verifyMutable(
            skillName: skillName,
            allTargets: allTargets,
            candidatePaths: candidatePaths
        )

        steps.append(DryRunStep(
            kind: .guardVerified,
            summary: "Verified '\(skillName.rawValue)' is unprotected across AgentKit, Skills CLI, and reverse-symlink targets."
        ))

        let sortedSecrets = sensitiveFiles.sorted()
        if !sortedSecrets.isEmpty {
            steps.append(DryRunStep(
                kind: .secretWarning,
                summary: "Sensitive file(s) (\(sortedSecrets.joined(separator: ", "))) will be moved to macOS Trash along with the skill folder."
            ))
        }

        for link in symlinksToUnlink {
            steps.append(DryRunStep(
                kind: .removeSymlink,
                summary: "Unlink symlink \(link.path)",
                sourcePath: link
            ))
        }

        for dir in realDirsToTrash {
            steps.append(DryRunStep(
                kind: .trash,
                summary: "Move \(dir.path) -> macOS Trash (recoverable via Put Back)",
                sourcePath: dir
            ))
        }

        if libSnap.exists {
            steps.append(DryRunStep(
                kind: .gitCommit,
                summary: "Record removal of '\(skillName.rawValue)' in ~/.skillx/library/.git"
            ))
        }

        return DryRunPlan(
            operationKind: .safeDelete,
            skillName: skillName,
            canonicalSourceURL: libSnap.exists ? librarySkillURL : realDirsToTrash.first,
            expectedSourceTreeHash: nil,
            targetAgentIds: Array(Set(preconditions.map(\.agentId))).sorted(),
            preconditions: preconditions,
            steps: steps,
            sensitiveFiles: sortedSecrets
        )
    }

    // MARK: - Execute

    public func execute(
        _ plan: DryRunPlan,
        allTargets: [AgentTarget],
        gitService: GitHistoryService
    ) async throws {
        guard plan.operationKind == .safeDelete else {
            throw GuardError.staleDryRunPlan("Plan is not a SafeDelete plan.")
        }

        let candidates = plan.preconditions.map(\.targetPath)
        try guardChecker.verifyMutable(
            skillName: plan.skillName,
            allTargets: allTargets,
            candidatePaths: candidates
        )
        try guardChecker.verifyPlanFreshness(plan)

        // Undo log restores unlinked symlinks & trashed directories if any step throws partway (Review #8)
        let fm = FileManager.default
        var undoActions: [() -> Void] = []
        var removedFromLibrary = false

        do {
            // 1. Unlink all symlinks first via POSIX unlink()
            for pre in plan.preconditions where pre.expectedIsSymlink {
                let targetPath = pre.targetPath
                let oldDest = pre.expectedSymlinkDestination
                try PreflightGuard.unlinkSymlink(at: targetPath)
                if let oldDest {
                    undoActions.append {
                        try? fm.createSymbolicLink(atPath: targetPath.path, withDestinationPath: oldDest)
                    }
                }
            }

            // 2. Move all real directories to macOS Trash
            for pre in plan.preconditions where !pre.expectedIsSymlink {
                if pre.agentId == SkillRecord.libraryAgentId {
                    removedFromLibrary = true
                }
                let origPath = pre.targetPath
                let trashedURL = try trashHandler(origPath)
                if let trashedURL {
                    undoActions.append {
                        try? fm.moveItem(at: trashedURL, to: origPath)
                    }
                }
            }
        } catch {
            for action in undoActions.reversed() {
                action()
            }
            throw error
        }

        // 3. Record deletion in Git if skill was in library
        if removedFromLibrary {
            try? await gitService.recordDeletion(skillName: plan.skillName)
        }
    }

    // MARK: - Project-Scope Isolated Safe Delete (Red-Team S1 / F2)

    /// Plans deleting a skill strictly inside `workspace`'s verified agent roots.
    /// NEVER touches `~/.skillx/library/<skillName>`, global agent roots, or other projects.
    public func planProjectDelete(
        skillName: SkillName,
        workspace: ProjectWorkspace
    ) throws -> DryRunPlan {
        let fm = FileManager.default
        let projectRoot = RootPathValidator.canonicalize(workspace.resolvedRootURL(homeDirectory: paths.homeDirectory))
        let projectPrefix = projectRoot.path.hasSuffix("/") ? projectRoot.path : projectRoot.path + "/"
        let canonLib = RootPathValidator.canonicalize(
            paths.libraryDirectory.appendingPathComponent(skillName.rawValue, isDirectory: true)
        ).path

        var candidatePaths: [URL] = []
        var preconditions: [TargetMountPrecondition] = []
        var steps: [DryRunStep] = []
        var sensitiveFiles: Set<String> = []
        var realDirsToTrash: [URL] = []
        var symlinksToUnlink: [URL] = []
        var personalLibraryRelPathsToUnexclude: [String] = []
        var seenPaths = Set<String>()

        // 1. Direct `<verifiedProjectAgentRoot>/<skillName>` matches across ALL project targets (including disabled ones)
        var verifiedRoots: [(target: ProjectAgentTarget, rootURL: URL)] = []
        for target in workspace.agentTargets {
            guard let validatedRel = try? RootPathValidator.validateProjectRelativeSkillsPath(target.relativeSkillsPath) else {
                continue
            }
            let unresolvedRoot = projectRoot.appendingPathComponent(validatedRel, isDirectory: true)
            guard fm.fileExists(atPath: unresolvedRoot.path),
                  let verifiedRoot = try? PreflightGuard.verifyProjectAgentRoot(unresolvedRoot, inside: projectRoot) else {
                continue
            }
            verifiedRoots.append((target, verifiedRoot))

            let directURL = verifiedRoot.appendingPathComponent(skillName.rawValue, isDirectory: true)
            let directSnap = PreflightGuard.inspectPath(directURL)
            if directSnap.exists && seenPaths.insert(directURL.path).inserted {
                candidatePaths.append(directURL)
                let treeHash = directSnap.isSymlink ? nil : driftAnalyzer.computeDirectoryManifest(at: directURL).treeHash
                preconditions.append(TargetMountPrecondition(
                    agentId: target.id,
                    targetPath: directURL,
                    expectedExists: true,
                    expectedIsSymlink: directSnap.isSymlink,
                    expectedSymlinkDestination: directSnap.symlinkDestination,
                    expectedTreeHash: treeHash
                ))
                if directSnap.isSymlink {
                    symlinksToUnlink.append(directURL)
                    if RootPathValidator.canonicalize(directURL).path == canonLib,
                       directURL.path.hasPrefix(projectPrefix) {
                        personalLibraryRelPathsToUnexclude.append(String(directURL.path.dropFirst(projectPrefix.count)))
                    }
                } else {
                    realDirsToTrash.append(directURL)
                    sensitiveFiles.formUnion(Self.collectSensitiveFiles(in: directURL))
                }
            }
        }

        // 2. Second pass: find any intra-project symlink pointing to doomed real dirs inside THIS project
        //    (NEVER includes `canonLib` in doomedCanonicalTargets — Red-Team F2!)
        var doomedCanonicalTargets = Set<String>()
        for dir in realDirsToTrash {
            doomedCanonicalTargets.insert(RootPathValidator.canonicalize(dir).path)
        }

        if !doomedCanonicalTargets.isEmpty {
            for (target, verifiedRoot) in verifiedRoots {
                guard let entries = try? fm.contentsOfDirectory(at: verifiedRoot, includingPropertiesForKeys: nil, options: []) else {
                    continue
                }
                for entry in entries where !seenPaths.contains(entry.path) {
                    let snap = PreflightGuard.inspectPath(entry)
                    guard snap.exists && snap.isSymlink else { continue }
                    let resolved = RootPathValidator.canonicalize(entry).path
                    if doomedCanonicalTargets.contains(resolved), seenPaths.insert(entry.path).inserted {
                        candidatePaths.append(entry)
                        preconditions.append(TargetMountPrecondition(
                            agentId: target.id,
                            targetPath: entry,
                            expectedExists: true,
                            expectedIsSymlink: true,
                            expectedSymlinkDestination: snap.symlinkDestination
                        ))
                        symlinksToUnlink.append(entry)
                    }
                }
            }
        }

        // 3. Fail-closed project ownership guard across ALL candidate paths (including intra-project dependent links!)
        try guardChecker.verifyMutableInProject(
            skillName: skillName,
            workspace: workspace,
            candidatePaths: candidatePaths
        )

        // 4. Inspect Git tracking state for warnings
        let isGitRepo = GitProjectHelper.resolveRepository(for: projectRoot) != nil
        let relPaths = candidatePaths.compactMap { url -> String? in
            guard url.path.hasPrefix(projectPrefix) else { return nil }
            return String(url.path.dropFirst(projectPrefix.count))
        }
        let gitStates = isGitRepo
            ? GitProjectHelper.inspectGitStates(projectRoot: projectRoot, relativePaths: relPaths)
            : [:]
        let trackedPaths = relPaths.filter { gitStates[$0] == .tracked }.sorted()

        steps.append(DryRunStep(
            kind: .guardVerified,
            summary: "Scoped to project '\(workspace.name)'. ~/.skillx/library/\(skillName.rawValue) and Global mounts will NOT be touched."
        ))

        if !trackedPaths.isEmpty {
            steps.append(DryRunStep(
                kind: .gitTrackedWarning,
                summary: "Removing Git-tracked project path(s): \(trackedPaths.joined(separator: ", "))."
            ))
        }

        let sortedSecrets = sensitiveFiles.sorted()
        if !sortedSecrets.isEmpty {
            steps.append(DryRunStep(
                kind: .secretWarning,
                summary: "Sensitive file(s) (\(sortedSecrets.joined(separator: ", "))) will be moved to macOS Trash."
            ))
        }

        for link in symlinksToUnlink {
            steps.append(DryRunStep(
                kind: .removeSymlink,
                summary: "Unlink project symlink \(link.path)",
                sourcePath: link
            ))
        }

        for dir in realDirsToTrash {
            steps.append(DryRunStep(
                kind: .trash,
                summary: "Move \(dir.path) -> macOS Trash (recoverable via Put Back)",
                sourcePath: dir
            ))
        }

        if isGitRepo {
            for rel in personalLibraryRelPathsToUnexclude.sorted() {
                steps.append(DryRunStep(
                    kind: .gitExcludeUpdate,
                    summary: "Remove '/\(rel)' from <gitCommonDir>/info/exclude"
                ))
            }
        }

        return DryRunPlan(
            operationKind: .projectSafeDelete,
            skillName: skillName,
            canonicalSourceURL: realDirsToTrash.first ?? symlinksToUnlink.first,
            expectedSourceTreeHash: nil,
            targetAgentIds: Array(Set(preconditions.map(\.agentId))).sorted(),
            preconditions: preconditions,
            steps: steps,
            sensitiveFiles: sortedSecrets,
            scopeKey: workspace.scopeKey,
            gitTrackedPaths: trackedPaths
        )
    }

    public func executeProjectDelete(
        _ plan: DryRunPlan,
        workspace: ProjectWorkspace
    ) throws {
        guard plan.operationKind == .projectSafeDelete else {
            throw GuardError.staleDryRunPlan("Plan is not a ProjectSafeDelete plan.")
        }
        // Ensure delete plan is strictly bound to its originating workspace (Review C3)
        guard plan.scopeKey == workspace.scopeKey else {
            throw GuardError.staleDryRunPlan("Project delete plan belongs to a different workspace.")
        }

        let projectRoot = RootPathValidator.canonicalize(workspace.resolvedRootURL(homeDirectory: paths.homeDirectory))
        let projectPrefix = projectRoot.path.hasSuffix("/") ? projectRoot.path : projectRoot.path + "/"
        let canonLib = RootPathValidator.canonicalize(
            paths.libraryDirectory.appendingPathComponent(plan.skillName.rawValue, isDirectory: true)
        ).path

        // Enforce strict project-root containment on EVERY precondition before touching disk (Red-Team S1)
        for pre in plan.preconditions {
            _ = try PreflightGuard.verifyProjectAgentRoot(
                pre.targetPath.deletingLastPathComponent(),
                inside: projectRoot
            )
        }

        let candidates = plan.preconditions.map(\.targetPath)
        try guardChecker.verifyMutableInProject(
            skillName: plan.skillName,
            workspace: workspace,
            candidatePaths: candidates
        )
        try guardChecker.verifyPlanFreshness(plan)

        let fm = FileManager.default
        let isGitRepo = GitProjectHelper.resolveRepository(for: projectRoot) != nil
        var undoActions: [() -> Void] = []
        var relPathsToUnexclude: [String] = []

        do {
            for pre in plan.preconditions where pre.expectedIsSymlink {
                let targetPath = pre.targetPath
                let oldDest = pre.expectedSymlinkDestination
                let wasPersonalLibLink = (RootPathValidator.canonicalize(targetPath).path == canonLib)
                try PreflightGuard.unlinkSymlink(at: targetPath)
                if let oldDest {
                    undoActions.append {
                        try? fm.createSymbolicLink(atPath: targetPath.path, withDestinationPath: oldDest)
                    }
                }
                if wasPersonalLibLink && targetPath.path.hasPrefix(projectPrefix) {
                    relPathsToUnexclude.append(String(targetPath.path.dropFirst(projectPrefix.count)))
                }
            }

            for pre in plan.preconditions where !pre.expectedIsSymlink {
                let origPath = pre.targetPath
                let trashedURL = try trashHandler(origPath)
                if let trashedURL {
                    undoActions.append {
                        try? fm.moveItem(at: trashedURL, to: origPath)
                    }
                }
            }
        } catch {
            for action in undoActions.reversed() {
                action()
            }
            throw error
        }

        if isGitRepo {
            for rel in relPathsToUnexclude {
                try? GitProjectHelper.syncExcludeEntry(
                    projectRoot: projectRoot,
                    projectRelativePath: rel,
                    present: false
                )
            }
        }
    }

    private static func collectSensitiveFiles(in dir: URL) -> [String] {
        let fm = FileManager.default
        var found: [String] = []
        if let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator {
                if url.lastPathComponent == ".git" {
                    enumerator.skipDescendants()
                    continue
                }
                if DirectoryScanner.isSensitiveFileName(url.lastPathComponent) {
                    found.append(url.lastPathComponent)
                }
            }
        }
        return found
    }
}
