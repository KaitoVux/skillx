import Foundation
import Darwin

// MARK: - GuardError

public enum GuardError: Error, LocalizedError, Equatable, Sendable {
    case lockfileUnreadable([LockfileError])
    case protectedByExternalManager(skillName: String, tier: OwnershipTier)
    case pathOutsideAllowedBoundary(String)
    case symlinkedProjectAgentRoot(String)
    case escapingInternalSymlink(skillName: String, relativePath: String)
    case staleDryRunPlan(String)
    case agentDoesNotSupportSymlink(String)
    case sourceNotFound(String)
    case circularSymlinkSync(String)
    case personalSymlinkCannotBeRelativeSynced(String)

    public var errorDescription: String? {
        switch self {
        case .lockfileUnreadable(let errors):
            let first = errors.first?.message ?? "External lockfile is unreadable."
            return "Mutations blocked (fail-closed): \(first)"
        case .protectedByExternalManager(let skillName, let tier):
            return "Skill '\(skillName)' is protected by \(tier.displayLabel) and cannot be modified by SkillX."
        case .pathOutsideAllowedBoundary(let path):
            return "Path '\(path)' is outside SkillX's allowed canonical roots."
        case .symlinkedProjectAgentRoot(let path):
            return "Project agent directory '\(path)' resolves outside the project root and is blocked for safety."
        case .escapingInternalSymlink(let skillName, let relativePath):
            return "Skill '\(skillName)' contains symlink '\(relativePath)' escaping its skill directory."
        case .staleDryRunPlan(let reason):
            return "Files changed since preview was generated: \(reason). Please review the updated plan."
        case .agentDoesNotSupportSymlink(let agentId):
            return "Agent '\(agentId)' is configured as read-only / does not support symlink mounting."
        case .sourceNotFound(let path):
            return "Source skill directory not found at '\(path)'."
        case .circularSymlinkSync(let reason):
            return "Sync blocked to prevent symlink cycle: \(reason)"
        case .personalSymlinkCannotBeRelativeSynced(let skillName):
            return "'\(skillName)' is mounted as a Personal Symlink to ~/.skillx/library/. Use 'Mount from Library' to add it to other agents instead of Git-portable Relative Symlink sync."
        }
    }
}

// MARK: - PreflightGuard (Red-Team F2/F3/F5)

/// Fail-closed preflight guard invoked before EVERY mutating operation.
/// Reloads all external lockfiles live, runs reverse-symlink protection checks,
/// validates canonical containment, checks escaping internal symlinks, and verifies
/// `DryRunPlan` freshness fingerprints.
public struct PreflightGuard: Sendable {
    public let paths: SkillXPaths
    public let scanner: DirectoryScanner
    public let driftAnalyzer: DriftAnalyzer

    public init(paths: SkillXPaths) {
        self.paths = paths
        self.scanner = DirectoryScanner(paths: paths)
        self.driftAnalyzer = DriftAnalyzer()
    }

    /// Re-reads all external lockfiles and verifies `skillName` is completely unprotected
    /// across ALL registered agent roots (including disabled targets & reverse symlinks).
    public func verifyMutable(
        skillName: SkillName,
        allTargets: [AgentTarget],
        candidatePaths: [URL] = []
    ) throws {
        // 1. Fail-closed lockfile reload across all registered roots (even disabled ones!)
        let enabledForScan = allTargets.map { target -> AgentTarget in
            var copy = target
            copy.isEnabled = true
            return copy
        }
        let liveScan = scanner.scan(targets: enabledForScan)
        if !liveScan.lockfileErrors.isEmpty {
            throw GuardError.lockfileUnreadable(liveScan.lockfileErrors)
        }

        // 2. Record-level protection check from live scan (includes reverse-symlink propagation!)
        if let liveRecord = liveScan.skills.first(where: { $0.name == skillName }),
           liveRecord.isProtected {
            throw GuardError.protectedByExternalManager(skillName: skillName.rawValue, tier: liveRecord.ownership)
        }

        // 3. Also classify explicit candidate paths directly (in case a skill lacks SKILL.md or is a broken link)
        let resolver = CompositeOwnershipResolver.standard(paths: paths)
        if !resolver.allLockfileErrors.isEmpty {
            throw GuardError.lockfileUnreadable(resolver.allLockfileErrors)
        }

        for path in candidatePaths {
            let root = path.deletingLastPathComponent()
            var st = stat()
            let isSym = (lstat(path.path, &st) == 0) && ((st.st_mode & S_IFMT) == S_IFLNK)
            let resolved: URL? = FileManager.default.fileExists(atPath: path.path)
                ? RootPathValidator.canonicalize(path)
                : nil
            let ctx = OwnershipContext(
                skillName: skillName,
                instancePath: path,
                resolvedPath: resolved,
                rootPath: root,
                isSymlink: isSym,
                libraryDirectory: paths.libraryDirectory
            )
            let result = resolver.classifySingle(ctx)
            if !result.errors.isEmpty {
                throw GuardError.lockfileUnreadable(result.errors)
            }
            if result.tier.isProtected {
                throw GuardError.protectedByExternalManager(skillName: skillName.rawValue, tier: result.tier)
            }
        }
    }

    /// Verifies that `targetPath` is strictly a direct child of `rootURL` matching `skillName`.
    public func verifyDirectChild(
        _ targetPath: URL,
        of rootURL: URL,
        skillName: SkillName
    ) throws {
        let canonicalRoot = RootPathValidator.canonicalize(rootURL).path
        let parentCanonical = RootPathValidator.canonicalize(targetPath.deletingLastPathComponent()).path
        guard parentCanonical == canonicalRoot,
              targetPath.lastPathComponent == skillName.rawValue else {
            throw GuardError.pathOutsideAllowedBoundary(targetPath.path)
        }
    }

    /// Verifies that a project agent skills root (e.g. `<project>/.claude/skills`) resolves canonically
    /// strictly inside `projectRoot` so symlinked parent directories (`<project>/.claude -> ~/.claude`)
    /// can never escape project blast-radius boundaries (Red-Team S1).
    public static func verifyProjectAgentRoot(
        _ agentRootURL: URL,
        inside projectRoot: URL
    ) throws -> URL {
        let canonicalProject = RootPathValidator.canonicalize(projectRoot)
        let strict = RootPathValidator.canonicalizeStrict(agentRootURL)
        guard strict.fullyResolved else {
            throw GuardError.symlinkedProjectAgentRoot(agentRootURL.path)
        }
        let canonicalAgent = strict.url
        let projectPrefix = canonicalProject.path.hasSuffix("/")
            ? canonicalProject.path
            : canonicalProject.path + "/"
        guard canonicalAgent.path != canonicalProject.path,
              canonicalAgent.path.hasPrefix(projectPrefix) else {
            throw GuardError.symlinkedProjectAgentRoot(agentRootURL.path)
        }
        return canonicalAgent
    }

    /// Fail-closed preflight guard scoped strictly to a `ProjectWorkspace` (Red-Team S1/S3).
    /// Reloads project lockfiles (`<project>/skills-lock.json` & `<project>/.agentkit/state/*`),
    /// checks reverse-symlink protection inside the project, and verifies `skillName` is unprotected.
    public func verifyMutableInProject(
        skillName: SkillName,
        workspace: ProjectWorkspace,
        candidatePaths: [URL] = []
    ) throws {
        var allEnabledWorkspace = workspace
        allEnabledWorkspace.agentTargets = workspace.agentTargets.map { t in
            var copy = t
            copy.isEnabled = true
            return copy
        }

        let liveScan = scanner.scanProject(
            workspace: allEnabledWorkspace,
            globalSkillNames: [],
            includeAvailableLibrary: false
        )
        if !liveScan.lockfileErrors.isEmpty {
            throw GuardError.lockfileUnreadable(liveScan.lockfileErrors)
        }
        if let liveRecord = liveScan.projectSkills.first(where: { $0.name == skillName }),
           liveRecord.isProtected {
            throw GuardError.protectedByExternalManager(skillName: skillName.rawValue, tier: liveRecord.ownership)
        }

        let resolver = CompositeOwnershipResolver.forScope(.project(workspace), paths: paths)
        if !resolver.allLockfileErrors.isEmpty {
            throw GuardError.lockfileUnreadable(resolver.allLockfileErrors)
        }

        for path in candidatePaths {
            let root = path.deletingLastPathComponent()
            var st = stat()
            let isSym = (lstat(path.path, &st) == 0) && ((st.st_mode & S_IFMT) == S_IFLNK)
            let resolved: URL? = FileManager.default.fileExists(atPath: path.path)
                ? RootPathValidator.canonicalize(path)
                : nil
            let ctx = OwnershipContext(
                skillName: skillName,
                instancePath: path,
                resolvedPath: resolved,
                rootPath: root,
                isSymlink: isSym,
                libraryDirectory: paths.libraryDirectory
            )
            let result = resolver.classifySingle(ctx)
            if !result.errors.isEmpty {
                throw GuardError.lockfileUnreadable(result.errors)
            }
            if result.tier.isProtected {
                throw GuardError.protectedByExternalManager(skillName: skillName.rawValue, tier: result.tier)
            }
        }
    }

    /// Computes a portable component-wise POSIX relative path from `linkURL`'s parent directory
    /// to `canonicalTargetURL`, ensuring both lie strictly inside `projectRoot` (Red-Team F3).
    public static func computeRelativeSymlinkPath(
        from linkURL: URL,
        to canonicalTargetURL: URL,
        inside projectRoot: URL
    ) throws -> String {
        let canonicalProject = RootPathValidator.canonicalize(projectRoot)
        let projectPrefix = canonicalProject.path.hasSuffix("/")
            ? canonicalProject.path
            : canonicalProject.path + "/"

        let linkParent = RootPathValidator.canonicalize(linkURL.deletingLastPathComponent())
        let target = RootPathValidator.canonicalize(canonicalTargetURL)

        guard linkParent.path.hasPrefix(projectPrefix) || linkParent.path == canonicalProject.path else {
            throw GuardError.pathOutsideAllowedBoundary(linkURL.path)
        }
        guard target.path != canonicalProject.path, target.path.hasPrefix(projectPrefix) else {
            throw GuardError.pathOutsideAllowedBoundary(target.path)
        }

        let fromComponents = linkParent.pathComponents
        let toComponents = target.pathComponents
        var commonCount = 0
        while commonCount < fromComponents.count &&
              commonCount < toComponents.count &&
              fromComponents[commonCount] == toComponents[commonCount] {
            commonCount += 1
        }

        let upCount = fromComponents.count - commonCount
        let ups = Array(repeating: "..", count: upCount)
        let downs = Array(toComponents.dropFirst(commonCount))
        let combined = ups + downs
        guard !combined.isEmpty else {
            throw GuardError.circularSymlinkSync("Source and destination resolve to the same directory.")
        }
        return combined.joined(separator: "/")
    }

    /// Ensures no symlink inside `sourceDirectory` points outside `sourceDirectory` (Red-Team F5).
    public func verifyNoEscapingInternalSymlinks(
        in sourceDirectory: URL,
        skillName: SkillName
    ) throws {
        let canonicalRoot = RootPathValidator.canonicalize(sourceDirectory)
        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        let fm = FileManager.default

        func walk(dir: URL, relPrefix: String, depth: Int) throws {
            guard depth <= DirectoryScanner.maxTreeDepth else { return }
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: []) else {
                return
            }
            for item in items {
                let name = item.lastPathComponent
                if name == ".git" { continue }
                let rel = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
                var st = stat()
                guard lstat(item.path, &st) == 0 else { continue }
                let mode = st.st_mode & S_IFMT
                if mode == S_IFLNK {
                    let strict = RootPathValidator.canonicalizeStrict(item)
                    if !strict.fullyResolved ||
                       (strict.url.path != canonicalRoot.path && !strict.url.path.hasPrefix(rootPrefix)) {
                        throw GuardError.escapingInternalSymlink(skillName: skillName.rawValue, relativePath: rel)
                    }
                } else if mode == S_IFDIR {
                    try walk(dir: item, relPrefix: rel, depth: depth + 1)
                }
            }
        }

        try walk(dir: canonicalRoot, relPrefix: "", depth: 0)
    }

    /// Verifies that a `DryRunPlan`'s source tree digest and target preconditions still match disk (Red-Team F3).
    public func verifyPlanFreshness(_ plan: DryRunPlan) throws {
        let fm = FileManager.default

        if let sourceURL = plan.canonicalSourceURL,
           let expectedHash = plan.expectedSourceTreeHash {
            let resolvedSource = RootPathValidator.canonicalize(sourceURL)
            guard fm.fileExists(atPath: resolvedSource.path) else {
                throw GuardError.staleDryRunPlan("Source '\(resolvedSource.lastPathComponent)' no longer exists")
            }
            let currentHash = driftAnalyzer.computeDirectoryManifest(at: resolvedSource).treeHash
            if currentHash != expectedHash {
                throw GuardError.staleDryRunPlan("Source directory contents changed")
            }
        }

        for pre in plan.preconditions {
            let state = Self.inspectPath(pre.targetPath)
            if state.exists != pre.expectedExists {
                throw GuardError.staleDryRunPlan("Path '\(pre.targetPath.path)' existence changed")
            }
            if state.isSymlink != pre.expectedIsSymlink {
                throw GuardError.staleDryRunPlan("Path '\(pre.targetPath.path)' type changed")
            }
            if pre.expectedIsSymlink && state.symlinkDestination != pre.expectedSymlinkDestination {
                throw GuardError.staleDryRunPlan("Symlink '\(pre.targetPath.path)' target changed")
            }
            if let expectedTree = pre.expectedTreeHash, !state.isSymlink, state.exists {
                let currentTree = driftAnalyzer.computeDirectoryManifest(at: pre.targetPath).treeHash
                if currentTree != expectedTree {
                    throw GuardError.staleDryRunPlan("Target directory '\(pre.targetPath.path)' changed")
                }
            }
        }
    }

    public struct PathSnapshot: Sendable {
        public let exists: Bool
        public let isSymlink: Bool
        public let symlinkDestination: String?
    }

    /// Inspects a path using `lstat` (distinguishes broken symlinks from missing paths!).
    public static func inspectPath(_ url: URL) -> PathSnapshot {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            return PathSnapshot(exists: false, isSymlink: false, symlinkDestination: nil)
        }
        let isSym = (st.st_mode & S_IFMT) == S_IFLNK
        let dest = isSym ? (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) : nil
        return PathSnapshot(exists: true, isSymlink: isSym, symlinkDestination: dest)
    }

    /// Removes a symlink strictly using POSIX `unlink()` (never `FileManager.removeItem`)
    /// to eliminate symlink-to-directory TOCTOU races (Red-Team F2).
    public static func unlinkSymlink(at url: URL) throws {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            return
        }
        guard (st.st_mode & S_IFMT) == S_IFLNK else {
            throw GuardError.staleDryRunPlan("Refused unlink: '\(url.path)' is not a symlink")
        }
        if Darwin.unlink(url.path) != 0 {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "unlink failed for \(url.path): \(String(cString: strerror(errno)))"]
            )
        }
    }
}
