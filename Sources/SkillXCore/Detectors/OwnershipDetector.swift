import Foundation

// MARK: - Ownership Detection Protocol & Context

public enum DetectionResult: Equatable, Sendable {
    case matched(OwnershipTier)
    case unmatched
    case unreadableLockfile(URL, String)
}

public struct OwnershipContext: Sendable {
    public let skillName: SkillName
    public let instancePath: URL
    public let resolvedPath: URL?
    public let rootPath: URL
    public let isSymlink: Bool
    public let libraryDirectory: URL

    public init(
        skillName: SkillName,
        instancePath: URL,
        resolvedPath: URL?,
        rootPath: URL,
        isSymlink: Bool,
        libraryDirectory: URL
    ) {
        self.skillName = skillName
        self.instancePath = instancePath
        self.resolvedPath = resolvedPath
        self.rootPath = rootPath
        self.isSymlink = isSymlink
        self.libraryDirectory = libraryDirectory
    }
}

/// Extension boundary for adding new external skill managers without changing `SkillRecord` or UI guard code.
public protocol OwnershipDetector: Sendable {
    var id: String { get }
    var lockfileErrors: [LockfileError] { get }
    func classify(_ context: OwnershipContext) -> DetectionResult
}

// MARK: - CompositeOwnershipResolver

public struct OwnershipResolutionOutput: Sendable {
    public let tiersByInstancePath: [String: OwnershipTier]
    public let lockfileErrors: [LockfileError]

    public init(tiersByInstancePath: [String: OwnershipTier], lockfileErrors: [LockfileError]) {
        self.tiersByInstancePath = tiersByInstancePath
        self.lockfileErrors = lockfileErrors
    }
}

/// Runs detectors in strict precedence order, enforces fail-closed lockfile error reporting,
/// and propagates `.externalDependentSymlink` protection to any real directory targeted by a
/// protected external symlink (Red-Team F2).
public struct CompositeOwnershipResolver: Sendable {
    public let detectors: [any OwnershipDetector]

    public init(detectors: [any OwnershipDetector]) {
        self.detectors = detectors
    }

    public static func standard(paths: SkillXPaths) -> CompositeOwnershipResolver {
        CompositeOwnershipResolver(detectors: [
            AgentKitDetector(paths: paths),
            PluginAndBuiltinDetector(),
            SkillsCLIDetector(paths: paths),
            SkillXLibraryDetector(libraryDirectory: paths.libraryDirectory)
        ])
    }

    /// Scope-aware resolver factory: Global uses global lockfiles; Project uses project-local
    /// `skills-lock.json` and project-scoped AgentKit state so corrupt lockfiles fail-closed per scope.
    public static func forScope(_ scope: SkillScope, paths: SkillXPaths) -> CompositeOwnershipResolver {
        switch scope {
        case .global:
            return standard(paths: paths)
        case .project(let workspace):
            let projectRoot = workspace.resolvedRootURL(homeDirectory: paths.homeDirectory)
            return CompositeOwnershipResolver(detectors: [
                AgentKitDetector(paths: paths, projectRoot: projectRoot),
                PluginAndBuiltinDetector(),
                ProjectSkillsCLIDetector(projectRoot: projectRoot),
                SkillXLibraryDetector(libraryDirectory: paths.libraryDirectory)
            ])
        }
    }

    public var allLockfileErrors: [LockfileError] {
        var seen = Set<String>()
        var result: [LockfileError] = []
        for detector in detectors {
            for err in detector.lockfileErrors where seen.insert(err.path.path).inserted {
                result.append(err)
            }
        }
        return result
    }

    /// Classifies a single instance without reverse-symlink propagation (used by unit tests & quick checks).
    public func classifySingle(_ context: OwnershipContext) -> (tier: OwnershipTier, errors: [LockfileError]) {
        var errors = allLockfileErrors
        var matchedTier: OwnershipTier?

        for detector in detectors {
            switch detector.classify(context) {
            case .matched(let tier):
                if matchedTier == nil {
                    matchedTier = tier
                }
            case .unreadableLockfile(let url, let message):
                if !errors.contains(where: { $0.path.path == url.path }) {
                    errors.append(LockfileError(path: url, message: message))
                }
            case .unmatched:
                continue
            }
        }

        // Fallback safety net: if AgentKit lockfile is unreadable, still protect `ak-*` skills.
        if matchedTier == nil, !errors.isEmpty, context.skillName.rawValue.hasPrefix("ak-") {
            matchedTier = .externalAgentKit(identity: "@agentkit/\(context.skillName.rawValue)", kit: nil)
        }

        return (matchedTier ?? .unmanagedLocal, errors)
    }

    /// Classifies all discovered instances and propagates `.externalDependentSymlink`
    /// protection to any real directory targeted by a protected symlink (e.g. `computer-use -> orca-computer-use`).
    public func resolveAll(_ contexts: [OwnershipContext]) -> OwnershipResolutionOutput {
        var errors = allLockfileErrors
        var tiers: [String: OwnershipTier] = [:]

        for ctx in contexts {
            let result = classifySingle(ctx)
            tiers[ctx.instancePath.path] = result.tier
            for err in result.errors where !errors.contains(where: { $0.path.path == err.path.path }) {
                errors.append(err)
            }
        }

        // Reverse-symlink dependency pass (Red-Team F2):
        // If a protected symlink resolves to path T, any context whose canonical path equals T
        // (and is not already higher-precedence protected) becomes `.externalDependentSymlink(by:)`.
        var protectedTargetCanonicalToSource: [String: String] = [:]
        for ctx in contexts {
            guard ctx.isSymlink,
                  let resolved = ctx.resolvedPath,
                  let tier = tiers[ctx.instancePath.path],
                  tier.isProtected else {
                continue
            }
            let canonicalTarget = RootPathValidator.canonicalize(resolved).path
            protectedTargetCanonicalToSource[canonicalTarget] = ctx.skillName.rawValue
        }

        if !protectedTargetCanonicalToSource.isEmpty {
            for ctx in contexts {
                let canonicalPath = RootPathValidator.canonicalize(ctx.resolvedPath ?? ctx.instancePath).path
                if let dependentSource = protectedTargetCanonicalToSource[canonicalPath] {
                    let existing = tiers[ctx.instancePath.path] ?? .unmanagedLocal
                    let promoted = OwnershipTier.externalDependentSymlink(by: dependentSource)
                    if !existing.isProtected {
                        tiers[ctx.instancePath.path] = promoted
                    }
                }
            }
        }

        return OwnershipResolutionOutput(tiersByInstancePath: tiers, lockfileErrors: errors)
    }
}
