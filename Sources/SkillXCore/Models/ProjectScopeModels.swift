import Foundation

// MARK: - Project Mount & Sync Policies

/// Configurable strategy when mounting a `~/.skillx/library/` skill into a project workspace.
public enum ProjectMountMode: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
    /// Live symlink `<project>/.<agent>/skills/<name> -> ~/.skillx/library/<name>`
    /// with optional automatic `.git/info/exclude` entry.
    case personalSymlink
    /// Dereferenced standalone copy inside `<project>/.<agent>/skills/<name>` for Git team sharing.
    case repoCopy

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .personalSymlink: return "Personal Symlink"
        case .repoCopy: return "Install Copy (Team)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .personalSymlink: return "Symlink"
        case .repoCopy: return "Repo Copy"
        }
    }
}

/// Configurable strategy when syncing a skill between agent directories inside the same project.
public enum ProjectSyncMode: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
    /// Portable relative symlink (e.g. `../../.agents/skills/<name>`), safe for Git & teammates.
    case relativeSymlink
    /// Independent dereferenced file copy into each destination agent directory.
    case copy

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .relativeSymlink: return "Relative Symlink"
        case .copy: return "Copy Files"
        }
    }

    public var shortLabel: String {
        switch self {
        case .relativeSymlink: return "Rel Link"
        case .copy: return "Copy"
        }
    }
}

/// Git tracking state of a skill directory or symlink inside a project repository.
public enum GitTrackingState: String, Hashable, Sendable, Codable {
    case tracked
    case ignoredOrExcluded
    case untracked
    case nonGitRepo
    case unknown

    public var badgeLabel: String? {
        switch self {
        case .tracked: return "Git"
        case .ignoredOrExcluded: return "Excluded"
        case .untracked: return "Untracked"
        case .nonGitRepo, .unknown: return nil
        }
    }
}

// MARK: - ProjectAgentTarget

/// Declarative definition of an AI coding agent's project-relative skills directory.
public struct ProjectAgentTarget: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public var displayName: String
    /// Relative path inside the project root (e.g. `.claude/skills`, `.agents/skills`).
    public var relativeSkillsPath: String
    public var supportsSymlinkMount: Bool
    public var isEnabled: Bool
    public var isCustom: Bool
    /// Other `ProjectAgentTarget.id` roots inside the same project that this runtime reads automatically.
    public var inheritedRootIds: [String]

    public init(
        id: String,
        displayName: String,
        relativeSkillsPath: String,
        supportsSymlinkMount: Bool = true,
        isEnabled: Bool = true,
        isCustom: Bool = false,
        inheritedRootIds: [String] = []
    ) {
        self.id = id
        self.displayName = displayName
        self.relativeSkillsPath = relativeSkillsPath
        self.supportsSymlinkMount = supportsSymlinkMount
        self.isEnabled = isEnabled
        self.isCustom = isCustom
        self.inheritedRootIds = inheritedRootIds
    }

    /// Resolves the absolute skills directory URL under `projectRoot` (without following symlinks yet).
    public func unresolvedURL(projectRoot: URL) -> URL {
        projectRoot.appendingPathComponent(relativeSkillsPath, isDirectory: true).standardizedFileURL
    }

    /// Converts into an `AgentTarget` anchored to `projectRoot` for UI and scanner interoperability.
    public func asAgentTarget(projectRoot: URL) -> AgentTarget {
        AgentTarget(
            id: id,
            displayName: displayName,
            skillsPath: unresolvedURL(projectRoot: projectRoot).path,
            supportsSymlinkMount: supportsSymlinkMount,
            isEnabled: isEnabled,
            isCustom: isCustom,
            inheritedRootIds: inheritedRootIds
        )
    }

    /// Verified default project-relative agent registry (zero overlapping canonical paths).
    public static func defaultProjectRegistry() -> [ProjectAgentTarget] {
        [
            ProjectAgentTarget(
                id: "claude-code",
                displayName: "Claude Code",
                relativeSkillsPath: ".claude/skills",
                supportsSymlinkMount: true,
                isEnabled: true,
                isCustom: false
            ),
            ProjectAgentTarget(
                id: "agents-shared",
                displayName: "Agents Shared",
                relativeSkillsPath: ".agents/skills",
                supportsSymlinkMount: true,
                isEnabled: true,
                isCustom: false
            ),
            ProjectAgentTarget(
                id: "codex",
                displayName: "Codex",
                relativeSkillsPath: ".codex/skills",
                supportsSymlinkMount: true,
                isEnabled: true,
                isCustom: false,
                inheritedRootIds: ["agents-shared"]
            ),
            ProjectAgentTarget(
                id: "opencode",
                displayName: "OpenCode",
                relativeSkillsPath: ".opencode/skills",
                supportsSymlinkMount: true,
                isEnabled: true,
                isCustom: false,
                inheritedRootIds: ["agents-shared", "claude-code"]
            ),
            ProjectAgentTarget(
                id: "cursor",
                displayName: "Cursor",
                relativeSkillsPath: ".cursor/skills",
                supportsSymlinkMount: true,
                isEnabled: true,
                isCustom: false
            ),
            ProjectAgentTarget(
                id: "gemini",
                displayName: "Gemini / Antigravity",
                relativeSkillsPath: ".gemini/skills",
                supportsSymlinkMount: true,
                isEnabled: true,
                isCustom: false,
                inheritedRootIds: ["agents-shared"]
            )
        ]
    }
}

// MARK: - ProjectWorkspace & SkillScope

/// A manually registered local project workspace managed by SkillX.
public struct ProjectWorkspace: Identifiable, Hashable, Sendable, Codable {
    public let id: UUID
    public var name: String
    /// Canonical absolute path string (or `~/`-prefixed) to the project root folder.
    public var rootPath: String
    /// Per-project overrides (nil falls back to `SkillXSettings` defaults).
    public var mountModeOverride: ProjectMountMode?
    public var syncModeOverride: ProjectSyncMode?
    public var autoGitExcludeOverride: Bool?
    public var agentTargets: [ProjectAgentTarget]
    public var addedAt: Date
    public var lastOpenedAt: Date?

    public init(
        id: UUID = UUID(),
        name: String,
        rootPath: String,
        mountModeOverride: ProjectMountMode? = nil,
        syncModeOverride: ProjectSyncMode? = nil,
        autoGitExcludeOverride: Bool? = nil,
        agentTargets: [ProjectAgentTarget] = ProjectAgentTarget.defaultProjectRegistry(),
        addedAt: Date = Date(),
        lastOpenedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.rootPath = rootPath
        self.mountModeOverride = mountModeOverride
        self.syncModeOverride = syncModeOverride
        self.autoGitExcludeOverride = autoGitExcludeOverride
        self.agentTargets = agentTargets
        self.addedAt = addedAt
        self.lastOpenedAt = lastOpenedAt
    }

    public var scopeKey: String {
        "project:\(id.uuidString)"
    }

    public func resolvedRootURL(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        RootPathValidator.expandPath(rootPath, homeDirectory: homeDirectory)
    }

    public func effectiveMountMode(defaults settings: SkillXSettings) -> ProjectMountMode {
        mountModeOverride ?? settings.defaultProjectMountMode
    }

    public func effectiveSyncMode(defaults settings: SkillXSettings) -> ProjectSyncMode {
        syncModeOverride ?? settings.defaultProjectSyncMode
    }

    public func effectiveAutoGitExclude(defaults settings: SkillXSettings) -> Bool {
        autoGitExcludeOverride ?? settings.defaultProjectAutoGitExclude
    }
}

/// Active workspace scope inside SkillX.
public enum SkillScope: Hashable, Sendable, Codable {
    case global
    case project(ProjectWorkspace)

    public var scopeKey: String {
        switch self {
        case .global: return "global"
        case .project(let workspace): return workspace.scopeKey
        }
    }

    public var isProject: Bool {
        if case .project = self { return true }
        return false
    }

    public var projectWorkspace: ProjectWorkspace? {
        if case .project(let ws) = self { return ws }
        return nil
    }

    public var displayName: String {
        switch self {
        case .global: return "Global (~)"
        case .project(let ws): return ws.name
        }
    }
}

/// Persisted project registry stored atomically (`0600`) at `~/.skillx/projects.json`.
public struct SkillXProjectsFile: Hashable, Sendable, Codable {
    public var schemaVersion: Int
    public var lastActiveScopeKey: String?
    public var projects: [ProjectWorkspace]

    public init(
        schemaVersion: Int = 1,
        lastActiveScopeKey: String? = "global",
        projects: [ProjectWorkspace] = []
    ) {
        self.schemaVersion = schemaVersion
        self.lastActiveScopeKey = lastActiveScopeKey
        self.projects = projects
    }

    public static func empty() -> SkillXProjectsFile {
        SkillXProjectsFile(schemaVersion: 1, lastActiveScopeKey: "global", projects: [])
    }
}
