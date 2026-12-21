import Foundation

public enum MountOutcome: Equatable, Sendable {
    case mounted(URL)
    case unmounted(URL)
    case alreadyInDesiredState
    case conflictWithLocalCopy(URL)
}

/// Manages single-agent symlink mounts/unmounts, loose-copy conflict replacement,
/// and `Detach` (converting library symlinks back to standalone local copies) (Red-Team F2/F7/F14).
public struct SymlinkMounter: Sendable {
    public let paths: SkillXPaths
    private let guardChecker: PreflightGuard
    private let driftAnalyzer: DriftAnalyzer

    public init(paths: SkillXPaths) {
        self.paths = paths
        self.guardChecker = PreflightGuard(paths: paths)
        self.driftAnalyzer = DriftAnalyzer()
    }

    // MARK: - Single-Agent Mount / Unmount (Preflight-Guarded Immediate)

    public func mount(
        skillName: SkillName,
        target: AgentTarget,
        allTargets: [AgentTarget],
        preverifiedMutable: Bool = false
    ) throws -> MountOutcome {
        guard target.supportsSymlinkMount else {
            throw GuardError.agentDoesNotSupportSymlink(target.id)
        }

        let librarySkillURL = paths.libraryDirectory.appendingPathComponent(skillName.rawValue, isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: librarySkillURL.path) else {
            throw GuardError.sourceNotFound(librarySkillURL.path)
        }

        let rootURL = try paths.rootValidator.validate(rawPath: target.skillsPath)
        let mountURL = rootURL.appendingPathComponent(skillName.rawValue, isDirectory: true)
        try guardChecker.verifyDirectChild(mountURL, of: rootURL, skillName: skillName)
        if !preverifiedMutable {
            try guardChecker.verifyMutable(
                skillName: skillName,
                allTargets: allTargets,
                candidatePaths: [librarySkillURL, mountURL]
            )
        }

        if !fm.fileExists(atPath: rootURL.path) {
            try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        }

        let canonLib = RootPathValidator.canonicalize(librarySkillURL).path
        let snap = PreflightGuard.inspectPath(mountURL)
        if snap.exists {
            if snap.isSymlink {
                let resolved = RootPathValidator.canonicalize(mountURL).path
                if resolved == canonLib && fm.fileExists(atPath: mountURL.path) {
                    return .alreadyInDesiredState
                }
                // Never silently destroy an unrelated user symlink pointing outside SkillX library (Review #5)
                if resolved != canonLib {
                    return .conflictWithLocalCopy(mountURL)
                }
                try PreflightGuard.unlinkSymlink(at: mountURL)
            } else {
                // Loose real directory occupies slot -> caller routes to Dry-Run conflict confirmation
                return .conflictWithLocalCopy(mountURL)
            }
        }

        try fm.createSymbolicLink(atPath: mountURL.path, withDestinationPath: librarySkillURL.path)
        return .mounted(mountURL)
    }

    public func unmount(
        skillName: SkillName,
        target: AgentTarget,
        allTargets: [AgentTarget],
        preverifiedMutable: Bool = false
    ) throws -> MountOutcome {
        let rootURL = try paths.rootValidator.validate(rawPath: target.skillsPath)
        let mountURL = rootURL.appendingPathComponent(skillName.rawValue, isDirectory: true)
        try guardChecker.verifyDirectChild(mountURL, of: rootURL, skillName: skillName)
        if !preverifiedMutable {
            try guardChecker.verifyMutable(
                skillName: skillName,
                allTargets: allTargets,
                candidatePaths: [mountURL]
            )
        }

        let snap = PreflightGuard.inspectPath(mountURL)
        guard snap.exists else {
            return .alreadyInDesiredState
        }
        guard snap.isSymlink else {
            // Never delete a loose real directory on a simple toggle off
            return .conflictWithLocalCopy(mountURL)
        }

        // Only unlink symlinks pointing into ~/.skillx/library/<skillName> (never unrelated user symlinks — Review #5)
        let librarySkillURL = paths.libraryDirectory.appendingPathComponent(skillName.rawValue, isDirectory: true)
        let canonLib = RootPathValidator.canonicalize(librarySkillURL).path
        let resolved = RootPathValidator.canonicalize(mountURL).path
        guard resolved == canonLib else {
            return .conflictWithLocalCopy(mountURL)
        }

        try PreflightGuard.unlinkSymlink(at: mountURL)
        return .unmounted(mountURL)
    }

    // MARK: - Replace Loose Copy Conflict (Dry-Run)

    public func planReplaceConflict(
        skillName: SkillName,
        target: AgentTarget,
        allTargets: [AgentTarget]
    ) throws -> DryRunPlan {
        guard target.supportsSymlinkMount else {
            throw GuardError.agentDoesNotSupportSymlink(target.id)
        }
        let librarySkillURL = paths.libraryDirectory.appendingPathComponent(skillName.rawValue, isDirectory: true)
        guard FileManager.default.fileExists(atPath: librarySkillURL.path) else {
            throw GuardError.sourceNotFound(librarySkillURL.path)
        }

        let rootURL = try paths.rootValidator.validate(rawPath: target.skillsPath)
        let mountURL = rootURL.appendingPathComponent(skillName.rawValue, isDirectory: true)
        try guardChecker.verifyDirectChild(mountURL, of: rootURL, skillName: skillName)
        try guardChecker.verifyMutable(
            skillName: skillName,
            allTargets: allTargets,
            candidatePaths: [librarySkillURL, mountURL]
        )

        let snap = PreflightGuard.inspectPath(mountURL)
        let existingTree = (!snap.isSymlink && snap.exists)
            ? driftAnalyzer.computeDirectoryManifest(at: mountURL).treeHash
            : nil
        let backupDest = paths.backupsDirectory
            .appendingPathComponent("conflict-\(Int(Date().timeIntervalSince1970))", isDirectory: true)
            .appendingPathComponent(target.id, isDirectory: true)
            .appendingPathComponent(skillName.rawValue, isDirectory: true)

        let steps: [DryRunStep] = [
            DryRunStep(kind: .guardVerified, summary: "Verified '\(skillName.rawValue)' is unprotected across external lockfiles."),
            DryRunStep(kind: .backup, summary: "Backup loose directory \(mountURL.path) -> \(backupDest.path)", sourcePath: mountURL, destinationPath: backupDest),
            DryRunStep(kind: .symlink, summary: "Mount symlink \(mountURL.path) -> \(librarySkillURL.path)", sourcePath: librarySkillURL, destinationPath: mountURL)
        ]

        return DryRunPlan(
            operationKind: .replaceLocalCopyWithSymlink,
            skillName: skillName,
            canonicalSourceURL: librarySkillURL,
            expectedSourceTreeHash: driftAnalyzer.computeDirectoryManifest(at: librarySkillURL).treeHash,
            targetAgentIds: [target.id],
            preconditions: [
                TargetMountPrecondition(
                    agentId: target.id,
                    targetPath: mountURL,
                    expectedExists: snap.exists,
                    expectedIsSymlink: snap.isSymlink,
                    expectedSymlinkDestination: snap.symlinkDestination,
                    expectedTreeHash: existingTree
                )
            ],
            steps: steps,
            sensitiveFiles: []
        )
    }

    public func executeReplaceConflict(
        _ plan: DryRunPlan,
        allTargets: [AgentTarget]
    ) throws {
        guard plan.operationKind == .replaceLocalCopyWithSymlink,
              let librarySkillURL = plan.canonicalSourceURL,
              let pre = plan.preconditions.first else {
            throw GuardError.staleDryRunPlan("Invalid conflict replacement plan.")
        }

        try guardChecker.verifyMutable(
            skillName: plan.skillName,
            allTargets: allTargets,
            candidatePaths: [librarySkillURL, pre.targetPath]
        )
        try guardChecker.verifyPlanFreshness(plan)
        try paths.ensureDirectories()

        let fm = FileManager.default
        let uniqueSuffix = String(UUID().uuidString.prefix(8).lowercased())
        let backupParent = paths.backupsDirectory
            .appendingPathComponent("conflict-\(Int(Date().timeIntervalSince1970))-\(uniqueSuffix)", isDirectory: true)
            .appendingPathComponent(pre.agentId, isDirectory: true)
        try fm.createDirectory(at: backupParent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let backupDest = backupParent.appendingPathComponent(plan.skillName.rawValue, isDirectory: true)

        let snap = PreflightGuard.inspectPath(pre.targetPath)
        if snap.isSymlink {
            let oldDest = snap.symlinkDestination
            try PreflightGuard.unlinkSymlink(at: pre.targetPath)
            do {
                try fm.createSymbolicLink(atPath: pre.targetPath.path, withDestinationPath: librarySkillURL.path)
            } catch {
                if let oldDest {
                    try? fm.createSymbolicLink(atPath: pre.targetPath.path, withDestinationPath: oldDest)
                }
                throw error
            }
        } else {
            try fm.moveItem(at: pre.targetPath, to: backupDest)
            do {
                try fm.createSymbolicLink(atPath: pre.targetPath.path, withDestinationPath: librarySkillURL.path)
            } catch {
                try? fm.moveItem(at: backupDest, to: pre.targetPath)
                throw error
            }
        }
    }

    // MARK: - Detach from SkillX Library (Dry-Run — Red-Team F14)

    /// Plans detaching a `skillx-managed` skill: converts all symlinks pointing to `~/.skillx/library/<name>`
    /// into standalone local copies in their respective agent directories.
    public func planDetach(
        skillName: SkillName,
        allTargets: [AgentTarget]
    ) throws -> DryRunPlan {
        let librarySkillURL = paths.libraryDirectory.appendingPathComponent(skillName.rawValue, isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: librarySkillURL.path) else {
            throw GuardError.sourceNotFound(librarySkillURL.path)
        }
        let canonLib = RootPathValidator.canonicalize(librarySkillURL).path

        var preconditions: [TargetMountPrecondition] = []
        var candidatePaths: [URL] = [librarySkillURL]
        var steps: [DryRunStep] = [
            DryRunStep(kind: .guardVerified, summary: "Verified '\(skillName.rawValue)' is unprotected across external lockfiles.")
        ]

        for target in allTargets {
            guard let rootURL = try? paths.rootValidator.validate(rawPath: target.skillsPath) else { continue }
            let mountURL = rootURL.appendingPathComponent(skillName.rawValue, isDirectory: true)
            let snap = PreflightGuard.inspectPath(mountURL)
            guard snap.exists && snap.isSymlink else { continue }
            let resolved = RootPathValidator.canonicalize(mountURL).path
            guard resolved == canonLib else { continue }

            candidatePaths.append(mountURL)
            preconditions.append(TargetMountPrecondition(
                agentId: target.id,
                targetPath: mountURL,
                expectedExists: true,
                expectedIsSymlink: true,
                expectedSymlinkDestination: snap.symlinkDestination
            ))
            steps.append(DryRunStep(
                kind: .detachCopy,
                summary: "Replace symlink at \(mountURL.path) with standalone local copy",
                sourcePath: librarySkillURL,
                destinationPath: mountURL
            ))
        }

        try guardChecker.verifyMutable(
            skillName: skillName,
            allTargets: allTargets,
            candidatePaths: candidatePaths
        )

        let libHash = driftAnalyzer.computeDirectoryManifest(at: librarySkillURL).treeHash
        return DryRunPlan(
            operationKind: .detach,
            skillName: skillName,
            canonicalSourceURL: librarySkillURL,
            expectedSourceTreeHash: libHash,
            targetAgentIds: preconditions.map(\.agentId),
            preconditions: preconditions,
            steps: steps,
            sensitiveFiles: []
        )
    }

    public func executeDetach(
        _ plan: DryRunPlan,
        allTargets: [AgentTarget]
    ) throws {
        guard plan.operationKind == .detach,
              let librarySkillURL = plan.canonicalSourceURL else {
            throw GuardError.staleDryRunPlan("Plan is not a Detach plan.")
        }

        let candidates = [librarySkillURL] + plan.preconditions.map(\.targetPath)
        try guardChecker.verifyMutable(
            skillName: plan.skillName,
            allTargets: allTargets,
            candidatePaths: candidates
        )
        try guardChecker.verifyPlanFreshness(plan)

        let fm = FileManager.default
        var undoActions: [() -> Void] = []
        do {
            for pre in plan.preconditions {
                let mountURL = pre.targetPath
                let oldDest = pre.expectedSymlinkDestination ?? librarySkillURL.path
                let staging = mountURL.deletingLastPathComponent()
                    .appendingPathComponent(".detach-\(UUID().uuidString)", isDirectory: true)
                try fm.copyItem(at: librarySkillURL, to: staging)
                do {
                    try PreflightGuard.unlinkSymlink(at: mountURL)
                    try fm.moveItem(at: staging, to: mountURL)
                    undoActions.append {
                        try? fm.removeItem(at: mountURL)
                        try? fm.createSymbolicLink(atPath: mountURL.path, withDestinationPath: oldDest)
                    }
                } catch {
                    try? fm.removeItem(at: staging)
                    throw error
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
