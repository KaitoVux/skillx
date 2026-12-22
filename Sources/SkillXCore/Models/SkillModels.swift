import Foundation

// MARK: - SkillName (Validated Single Path Component)

/// Strict validated directory basename for a skill.
/// Rejects path separators, null bytes, `..`, leading `.` or `-`, and names > 64 chars.
public struct SkillName: Hashable, Sendable, Codable, Comparable, CustomStringConvertible {
    public let rawValue: String

    public static let maxLength = 64

    public enum ValidationError: Error, LocalizedError, Equatable, Sendable {
        case empty
        case tooLong(Int)
        case invalidCharacters(String)
        case pathTraversal(String)

        public var errorDescription: String? {
            switch self {
            case .empty:
                return "Skill name cannot be empty."
            case .tooLong(let length):
                return "Skill name length \(length) exceeds maximum \(SkillName.maxLength) characters."
            case .invalidCharacters(let name):
                return "Skill name '\(name)' contains disallowed characters. Must match ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$."
            case .pathTraversal(let name):
                return "Skill name '\(name)' is rejected for path safety."
            }
        }
    }

    public init(_ rawValue: String) throws {
        guard !rawValue.isEmpty else {
            throw ValidationError.empty
        }
        guard rawValue.count <= Self.maxLength else {
            throw ValidationError.tooLong(rawValue.count)
        }
        if rawValue.contains("/") || rawValue.contains("\\") || rawValue.contains("\0") || rawValue.contains("..") {
            throw ValidationError.pathTraversal(rawValue)
        }
        if rawValue.hasPrefix(".") || rawValue.hasPrefix("-") {
            throw ValidationError.pathTraversal(rawValue)
        }
        let scalars = rawValue.unicodeScalars
        guard let first = scalars.first, Self.isASCIIAlphanumeric(first) else {
            throw ValidationError.invalidCharacters(rawValue)
        }
        for scalar in scalars.dropFirst() {
            if !Self.isAllowedBodyScalar(scalar) {
                throw ValidationError.invalidCharacters(rawValue)
            }
        }
        self.rawValue = rawValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        try self.init(raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    public static func < (lhs: SkillName, rhs: SkillName) -> Bool {
        lhs.rawValue.localizedCaseInsensitiveCompare(rhs.rawValue) == .orderedAscending
    }

    private static func isASCIIAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 0x30 && scalar.value <= 0x39) || // 0-9
        (scalar.value >= 0x41 && scalar.value <= 0x5A) || // A-Z
        (scalar.value >= 0x61 && scalar.value <= 0x7A)    // a-z
    }

    private static func isAllowedBodyScalar(_ scalar: UnicodeScalar) -> Bool {
        isASCIIAlphanumeric(scalar) ||
        scalar.value == 0x2E || // .
        scalar.value == 0x5F || // _
        scalar.value == 0x2D    // -
    }
}

// MARK: - OwnershipTier

public enum OwnershipTier: Hashable, Sendable, Codable {
    case externalAgentKit(identity: String, kit: String?)
    case externalSkillsCLI(source: String)
    case externalPlugin
    case externalBuiltin
    case externalDependentSymlink(by: String)
    case skillXLibrary
    case unmanagedLocal

    /// All external ownership tiers are strictly read-only in SkillX.
    public var isProtected: Bool {
        switch self {
        case .externalAgentKit, .externalSkillsCLI, .externalPlugin, .externalBuiltin, .externalDependentSymlink:
            return true
        case .skillXLibrary, .unmanagedLocal:
            return false
        }
    }

    public var isAgentKit: Bool {
        if case .externalAgentKit = self { return true }
        return false
    }

    public var isBuiltin: Bool {
        if case .externalBuiltin = self { return true }
        return false
    }

    /// External tiers whose copies are managed by upstream runtimes (`ak` or `.system`/`builtin`)
    /// and have no actionable diff/sync workflow in SkillX.
    public var skipsDriftTracking: Bool {
        isAgentKit || isBuiltin
    }

    public var isSkillXManaged: Bool {
        if case .skillXLibrary = self { return true }
        return false
    }

    public var isUnmanagedLocal: Bool {
        if case .unmanagedLocal = self { return true }
        return false
    }

    public var shortBadge: String {
        switch self {
        case .externalAgentKit: return "ak"
        case .externalSkillsCLI: return "CLI"
        case .externalPlugin: return "Plugin"
        case .externalBuiltin: return "Built-in"
        case .externalDependentSymlink: return "Linked"
        case .skillXLibrary: return "SX"
        case .unmanagedLocal: return "Local"
        }
    }

    public var displayLabel: String {
        switch self {
        case .externalAgentKit(let identity, let kit):
            if let kit, !kit.isEmpty {
                return "AgentKit (\(identity) · \(kit))"
            }
            return "AgentKit (\(identity))"
        case .externalSkillsCLI(let source):
            return "Skills CLI (\(source))"
        case .externalPlugin:
            return "External Plugin"
        case .externalBuiltin:
            return "System Built-in"
        case .externalDependentSymlink(let by):
            return "Protected Target (linked by \(by))"
        case .skillXLibrary:
            return "SkillX Library"
        case .unmanagedLocal:
            return "Unmanaged Local"
        }
    }

    /// Higher precedence wins when aggregating multiple instances of the same skill name.
    /// Any protected tier strictly dominates unprotected tiers (Red-Team F7).
    public var aggregationPrecedence: Int {
        switch self {
        case .externalAgentKit: return 70
        case .externalBuiltin: return 60
        case .externalPlugin: return 50
        case .externalSkillsCLI: return 40
        case .externalDependentSymlink: return 30
        case .skillXLibrary: return 20
        case .unmanagedLocal: return 10
        }
    }
}

// MARK: - MountState

public enum MountState: Hashable, Sendable, Codable {
    case symlink(target: URL)
    case relativeSymlink(rawTarget: String, resolved: URL)
    case copy
    case agentKitCopy
    case brokenSymlink(target: String)
    case notMounted

    public var label: String {
        switch self {
        case .symlink: return "Symlink"
        case .relativeSymlink: return "Rel Link"
        case .copy: return "Copy"
        case .agentKitCopy: return "ak Copy"
        case .brokenSymlink: return "Broken Symlink"
        case .notMounted: return "Not mounted"
        }
    }

    public var isBroken: Bool {
        if case .brokenSymlink = self { return true }
        return false
    }

    public var isMounted: Bool {
        if case .notMounted = self { return false }
        return true
    }

    public var isSymlinkLike: Bool {
        switch self {
        case .symlink, .relativeSymlink: return true
        default: return false
        }
    }
}

// MARK: - Health Findings

public enum SkillHealthSeverity: String, Hashable, Sendable, Codable, Comparable {
    case info
    case warning
    case error

    private var rank: Int {
        switch self {
        case .info: return 0
        case .warning: return 1
        case .error: return 2
        }
    }

    public static func < (lhs: SkillHealthSeverity, rhs: SkillHealthSeverity) -> Bool {
        lhs.rank < rhs.rank
    }
}

public struct SkillHealthFinding: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public let severity: SkillHealthSeverity
    public let code: String
    public let message: String
    public let agentId: String?

    public init(
        severity: SkillHealthSeverity,
        code: String,
        message: String,
        agentId: String? = nil
    ) {
        self.id = "\(code):\(agentId ?? "global"):\(message)"
        self.severity = severity
        self.code = code
        self.message = message
        self.agentId = agentId
    }
}

// MARK: - SkillFrontmatter

public struct SkillFrontmatter: Hashable, Sendable, Codable {
    public let name: String?
    public let description: String?
    public let license: String?
    public let compatibility: String?
    public let version: String?
    public let metadata: [String: String]
    public let rawYAML: String
    public let body: String
    public let isValidSpec: Bool
    public let validationFindings: [SkillHealthFinding]

    public init(
        name: String?,
        description: String?,
        license: String?,
        compatibility: String?,
        version: String?,
        metadata: [String: String],
        rawYAML: String,
        body: String,
        isValidSpec: Bool,
        validationFindings: [SkillHealthFinding]
    ) {
        self.name = name
        self.description = description
        self.license = license
        self.compatibility = compatibility
        self.version = version
        self.metadata = metadata
        self.rawYAML = rawYAML
        self.body = body
        self.isValidSpec = isValidSpec
        self.validationFindings = validationFindings
    }
}

// MARK: - SkillInstance

public struct SkillInstance: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public let agentId: String
    public let agentDisplayName: String
    public let path: URL
    public let resolvedPath: URL?
    public let mountState: MountState
    public let ownership: OwnershipTier
    public let skillMDHash: String?
    public let treeHash: String?
    public let modifiedAt: Date?
    public let diskBytes: Int64
    public let hasSensitiveFiles: Bool
    public let sensitiveFiles: [String]
    public let frontmatter: SkillFrontmatter?
    public let scopeKey: String
    public let gitTrackingState: GitTrackingState

    public init(
        agentId: String,
        agentDisplayName: String,
        path: URL,
        resolvedPath: URL?,
        mountState: MountState,
        ownership: OwnershipTier,
        skillMDHash: String?,
        treeHash: String?,
        modifiedAt: Date?,
        diskBytes: Int64,
        hasSensitiveFiles: Bool = false,
        sensitiveFiles: [String] = [],
        frontmatter: SkillFrontmatter? = nil,
        scopeKey: String = "global",
        gitTrackingState: GitTrackingState = .nonGitRepo
    ) {
        self.id = "\(scopeKey)::\(agentId)::\(path.path)"
        self.agentId = agentId
        self.agentDisplayName = agentDisplayName
        self.path = path
        self.resolvedPath = resolvedPath
        self.mountState = mountState
        self.ownership = ownership
        self.skillMDHash = skillMDHash
        self.treeHash = treeHash
        self.modifiedAt = modifiedAt
        self.diskBytes = diskBytes
        self.hasSensitiveFiles = hasSensitiveFiles
        self.sensitiveFiles = sensitiveFiles
        self.frontmatter = frontmatter
        self.scopeKey = scopeKey
        self.gitTrackingState = gitTrackingState
    }
}

// MARK: - SkillFileNode (Lazy Directory Tree)

public struct SkillFileNode: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public let name: String
    public let relativePath: String
    public let url: URL
    public let isDirectory: Bool
    public let isSymlink: Bool
    public let isEscapingSymlink: Bool
    public let isExecutable: Bool
    public let isSensitive: Bool
    public let sizeBytes: Int64
    public let children: [SkillFileNode]?

    public init(
        name: String,
        relativePath: String,
        url: URL,
        isDirectory: Bool,
        isSymlink: Bool = false,
        isEscapingSymlink: Bool = false,
        isExecutable: Bool = false,
        isSensitive: Bool = false,
        sizeBytes: Int64 = 0,
        children: [SkillFileNode]? = nil
    ) {
        self.id = relativePath
        self.name = name
        self.relativePath = relativePath
        self.url = url
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.isEscapingSymlink = isEscapingSymlink
        self.isExecutable = isExecutable
        self.isSensitive = isSensitive
        self.sizeBytes = sizeBytes
        self.children = children
    }
}

// MARK: - SkillRecord

public struct SkillRecord: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public let name: SkillName
    public let displayName: String
    public let description: String
    public let version: String?
    public let ownership: OwnershipTier
    public let libraryPath: URL?
    public let instances: [SkillInstance]
    public let isDrifted: Bool
    public let differingSiblingFiles: [String]
    public let healthFindings: [SkillHealthFinding]
    public let estimatedMetadataTokens: Int
    public let totalDiskBytes: Int64
    public let hasSensitiveFiles: Bool
    public let sensitiveFiles: [String]
    public let frontmatter: SkillFrontmatter?
    public let scopeKey: String
    public let shadowsGlobalSkill: Bool
    public let isAvailableFromLibraryOnly: Bool
    public let gitTrackingSummary: GitTrackingState

    public init(
        name: SkillName,
        displayName: String,
        description: String,
        version: String?,
        ownership: OwnershipTier,
        libraryPath: URL?,
        instances: [SkillInstance],
        isDrifted: Bool,
        differingSiblingFiles: [String],
        healthFindings: [SkillHealthFinding],
        estimatedMetadataTokens: Int,
        totalDiskBytes: Int64,
        hasSensitiveFiles: Bool,
        sensitiveFiles: [String],
        frontmatter: SkillFrontmatter?,
        scopeKey: String = "global",
        shadowsGlobalSkill: Bool = false,
        isAvailableFromLibraryOnly: Bool = false,
        gitTrackingSummary: GitTrackingState = .nonGitRepo
    ) {
        self.id = scopeKey == "global"
            ? name.rawValue
            : (isAvailableFromLibraryOnly ? "\(scopeKey)::avail::\(name.rawValue)" : "\(scopeKey)::\(name.rawValue)")
        self.name = name
        self.displayName = displayName
        self.description = description
        self.version = version
        self.ownership = ownership
        self.libraryPath = libraryPath
        self.instances = instances
        self.isDrifted = isDrifted
        self.differingSiblingFiles = differingSiblingFiles
        self.healthFindings = healthFindings
        self.estimatedMetadataTokens = estimatedMetadataTokens
        self.totalDiskBytes = totalDiskBytes
        self.hasSensitiveFiles = hasSensitiveFiles
        self.sensitiveFiles = sensitiveFiles
        self.frontmatter = frontmatter
        self.scopeKey = scopeKey
        self.shadowsGlobalSkill = shadowsGlobalSkill
        self.isAvailableFromLibraryOnly = isAvailableFromLibraryOnly
        self.gitTrackingSummary = gitTrackingSummary
    }

    public var isProtected: Bool { ownership.isProtected }

    public var isProjectScope: Bool { scopeKey != "global" }

    public var hasErrors: Bool {
        healthFindings.contains { $0.severity == .error }
    }

    public var hasWarnings: Bool {
        healthFindings.contains { $0.severity == .warning }
    }

    public var hasHealthIssues: Bool {
        hasErrors || hasWarnings
    }

    /// Mounted agent instances (excluding the synthetic library entry if stored separately).
    public var agentInstances: [SkillInstance] {
        instances.filter { $0.agentId != SkillRecord.libraryAgentId }
    }

    /// Best source URL for inspecting files or opening `SKILL.md`.
    /// In project scope (for mounted/repo skills), prefers the active project instance so shadowed
    /// repo-local skills never mistakenly open `~/.skillx/library/` (Red-Team F2).
    public var primarySourceURL: URL? {
        if isProjectScope && !isAvailableFromLibraryOnly {
            if let activeProject = agentInstances.first(where: { !$0.mountState.isBroken }) {
                return activeProject.resolvedPath ?? activeProject.path
            }
            if let anyProject = agentInstances.first {
                return anyProject.path
            }
        }
        if let libraryPath {
            return libraryPath
        }
        return instances.first(where: { !$0.mountState.isBroken })?.resolvedPath
            ?? instances.first?.path
    }

    public static let libraryAgentId = "__skillx_library__"
}

// MARK: - LockfileError & ScanResult

public struct LockfileError: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public let path: URL
    public let message: String

    public init(path: URL, message: String) {
        self.id = path.path
        self.path = path
        self.message = message
    }
}

public struct ScanResult: Sendable {
    public let skills: [SkillRecord]
    public let lockfileErrors: [LockfileError]
    public let scannedAt: Date
    public let durationMs: Double

    public init(
        skills: [SkillRecord],
        lockfileErrors: [LockfileError],
        scannedAt: Date = Date(),
        durationMs: Double = 0
    ) {
        self.skills = skills
        self.lockfileErrors = lockfileErrors
        self.scannedAt = scannedAt
        self.durationMs = durationMs
    }

    public var isLockfileGuardTripped: Bool {
        !lockfileErrors.isEmpty
    }
}

public struct ProjectScanResult: Sendable {
    public let projectSkills: [SkillRecord]
    public let availableLibrarySkills: [SkillRecord]
    public let lockfileErrors: [LockfileError]
    public let isGitRepository: Bool
    public let gitBranch: String?
    public let escapedAgentRootErrors: [String]
    public let scannedAt: Date
    public let durationMs: Double

    public init(
        projectSkills: [SkillRecord],
        availableLibrarySkills: [SkillRecord],
        lockfileErrors: [LockfileError],
        isGitRepository: Bool,
        gitBranch: String?,
        escapedAgentRootErrors: [String] = [],
        scannedAt: Date = Date(),
        durationMs: Double = 0
    ) {
        self.projectSkills = projectSkills
        self.availableLibrarySkills = availableLibrarySkills
        self.lockfileErrors = lockfileErrors
        self.isGitRepository = isGitRepository
        self.gitBranch = gitBranch
        self.escapedAgentRootErrors = escapedAgentRootErrors
        self.scannedAt = scannedAt
        self.durationMs = durationMs
    }

    public var isLockfileGuardTripped: Bool {
        !lockfileErrors.isEmpty
    }
}
