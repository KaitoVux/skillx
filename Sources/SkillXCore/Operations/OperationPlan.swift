import Foundation

// MARK: - DryRunStep & DryRunPlan (Red-Team F1/F3/F7)

public enum OperationKind: String, Hashable, Sendable, Codable {
    case moveToLibrary
    case safeDelete
    case detach
    case replaceLocalCopyWithSymlink
    case mountToProject
    case unmountFromProject
    case promoteToLibrary
    case intraProjectSync
    case projectSafeDelete
}

public enum DryRunStepKind: String, Hashable, Sendable, Codable {
    case copy
    case backup
    case symlink
    case relativeSymlink
    case removeSymlink
    case detachCopy
    case trash
    case gitCommit
    case gitExcludeUpdate
    case gitTrackedWarning
    case guardVerified
    case secretWarning

    public var badgeTag: String {
        switch self {
        case .copy: return "COPY"
        case .backup: return "BACKUP"
        case .symlink: return "SYMLINK"
        case .relativeSymlink: return "REL LINK"
        case .removeSymlink: return "CLEANUP"
        case .detachCopy: return "DETACH"
        case .trash: return "TRASH"
        case .gitCommit: return "GIT"
        case .gitExcludeUpdate: return "EXCLUDE"
        case .gitTrackedWarning: return "GIT WARN"
        case .guardVerified: return "GUARD"
        case .secretWarning: return "SECRET"
        }
    }
}

public struct DryRunStep: Identifiable, Hashable, Sendable, Codable {
    public let id: UUID
    public let kind: DryRunStepKind
    public let summary: String
    public let sourcePath: URL?
    public let destinationPath: URL?

    public init(
        id: UUID = UUID(),
        kind: DryRunStepKind,
        summary: String,
        sourcePath: URL? = nil,
        destinationPath: URL? = nil
    ) {
        self.id = id
        self.kind = kind
        self.summary = summary
        self.sourcePath = sourcePath
        self.destinationPath = destinationPath
    }
}

/// Captures expected filesystem state at plan-time so `PreflightGuard` can reject
/// stale Dry-Run plans if files changed before user confirmation (Red-Team F3 TOCTOU).
public struct TargetMountPrecondition: Hashable, Sendable, Codable {
    public let agentId: String
    public let targetPath: URL
    public let expectedExists: Bool
    public let expectedIsSymlink: Bool
    public let expectedSymlinkDestination: String?
    public let expectedTreeHash: String?

    public init(
        agentId: String,
        targetPath: URL,
        expectedExists: Bool,
        expectedIsSymlink: Bool,
        expectedSymlinkDestination: String? = nil,
        expectedTreeHash: String? = nil
    ) {
        self.agentId = agentId
        self.targetPath = targetPath
        self.expectedExists = expectedExists
        self.expectedIsSymlink = expectedIsSymlink
        self.expectedSymlinkDestination = expectedSymlinkDestination
        self.expectedTreeHash = expectedTreeHash
    }
}

public struct DryRunPlan: Identifiable, Hashable, Sendable, Codable {
    public let id: UUID
    public let operationKind: OperationKind
    public let skillName: SkillName
    public let canonicalSourceURL: URL?
    public let expectedSourceTreeHash: String?
    public let targetAgentIds: [String]
    public let preconditions: [TargetMountPrecondition]
    public let steps: [DryRunStep]
    public let sensitiveFiles: [String]
    public let createdAt: Date
    public let scopeKey: String?
    public let projectMountMode: ProjectMountMode?
    public let projectSyncMode: ProjectSyncMode?
    public let autoGitExclude: Bool
    public let gitTrackedPaths: [String]
    public let willOverwriteLibrary: Bool
    public let sourceAgentId: String?

    public init(
        id: UUID = UUID(),
        operationKind: OperationKind,
        skillName: SkillName,
        canonicalSourceURL: URL?,
        expectedSourceTreeHash: String?,
        targetAgentIds: [String],
        preconditions: [TargetMountPrecondition],
        steps: [DryRunStep],
        sensitiveFiles: [String],
        createdAt: Date = Date(),
        scopeKey: String? = nil,
        projectMountMode: ProjectMountMode? = nil,
        projectSyncMode: ProjectSyncMode? = nil,
        autoGitExclude: Bool = false,
        gitTrackedPaths: [String] = [],
        willOverwriteLibrary: Bool = false,
        sourceAgentId: String? = nil
    ) {
        self.id = id
        self.operationKind = operationKind
        self.skillName = skillName
        self.canonicalSourceURL = canonicalSourceURL
        self.expectedSourceTreeHash = expectedSourceTreeHash
        self.targetAgentIds = targetAgentIds
        self.preconditions = preconditions
        self.steps = steps
        self.sensitiveFiles = sensitiveFiles
        self.createdAt = createdAt
        self.scopeKey = scopeKey
        self.projectMountMode = projectMountMode
        self.projectSyncMode = projectSyncMode
        self.autoGitExclude = autoGitExclude
        self.gitTrackedPaths = gitTrackedPaths
        self.willOverwriteLibrary = willOverwriteLibrary
        self.sourceAgentId = sourceAgentId
    }

    public var hasSecretWarning: Bool {
        !sensitiveFiles.isEmpty || steps.contains { $0.kind == .secretWarning }
    }

    public var hasGitTrackedWarning: Bool {
        !gitTrackedPaths.isEmpty || steps.contains { $0.kind == .gitTrackedWarning }
    }
}
