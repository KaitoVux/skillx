import Foundation

// MARK: - SkillProfile (Red-Team F6)

/// Defines which `skillx-managed` skills should be mounted in each agent.
/// Never touches `ak` or other external read-only skills.
public struct SkillProfile: Identifiable, Hashable, Sendable, Codable {
    public let id: UUID
    public var name: String
    /// Maps `AgentTarget.id` -> Set of `SkillName.rawValue` mounted for that agent.
    public var mountsByAgent: [String: Set<String>]
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        mountsByAgent: [String: Set<String>] = [:],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.mountsByAgent = mountsByAgent
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Total unique skill names referenced across all agents in this profile.
    public var uniqueSkillCount: Int {
        Set(mountsByAgent.values.flatMap { $0 }).count
    }

    public static func defaultSeed() -> SkillProfile {
        SkillProfile(
            name: "Default",
            mountsByAgent: [:]
        )
    }
}

public struct SkillXProfilesFile: Hashable, Sendable, Codable {
    public var schemaVersion: Int
    public var activeProfileId: UUID
    public var profiles: [SkillProfile]

    public init(
        schemaVersion: Int = 1,
        activeProfileId: UUID,
        profiles: [SkillProfile]
    ) {
        self.schemaVersion = schemaVersion
        self.activeProfileId = activeProfileId
        self.profiles = profiles
    }

    public static func defaultSeed() -> SkillXProfilesFile {
        let defaultProfile = SkillProfile.defaultSeed()
        return SkillXProfilesFile(
            schemaVersion: 1,
            activeProfileId: defaultProfile.id,
            profiles: [defaultProfile]
        )
    }

    public var activeProfile: SkillProfile? {
        profiles.first { $0.id == activeProfileId } ?? profiles.first
    }
}

// MARK: - EditorPreference (Explicit Bundle IDs — Red-Team F12)

public struct EditorAppOption: Identifiable, Hashable, Sendable, Codable {
    public let id: String // Bundle identifier
    public let displayName: String

    public init(bundleID: String, displayName: String) {
        self.id = bundleID
        self.displayName = displayName
    }

    public static let presets: [EditorAppOption] = [
        EditorAppOption(bundleID: "com.microsoft.VSCode", displayName: "Visual Studio Code"),
        EditorAppOption(bundleID: "com.todesktop.230313mzl4w4u92", displayName: "Cursor"),
        EditorAppOption(bundleID: "dev.zed.Zed", displayName: "Zed"),
        EditorAppOption(bundleID: "com.apple.TextEdit", displayName: "TextEdit")
    ]

    public static let fallbackBundleID = "com.apple.TextEdit"
}

// MARK: - SkillXSettings

public struct SkillXSettings: Hashable, Sendable, Codable {
    public var schemaVersion: Int
    public var targets: [AgentTarget]
    public var defaultEditorBundleID: String
    public var defaultProjectMountMode: ProjectMountMode
    public var defaultProjectAutoGitExclude: Bool
    public var defaultProjectSyncMode: ProjectSyncMode

    public init(
        schemaVersion: Int = 2,
        targets: [AgentTarget] = AgentTarget.defaultRegistry(),
        defaultEditorBundleID: String = EditorAppOption.fallbackBundleID,
        defaultProjectMountMode: ProjectMountMode = .personalSymlink,
        defaultProjectAutoGitExclude: Bool = true,
        defaultProjectSyncMode: ProjectSyncMode = .relativeSymlink
    ) {
        self.schemaVersion = schemaVersion
        self.targets = targets
        self.defaultEditorBundleID = defaultEditorBundleID
        self.defaultProjectMountMode = defaultProjectMountMode
        self.defaultProjectAutoGitExclude = defaultProjectAutoGitExclude
        self.defaultProjectSyncMode = defaultProjectSyncMode
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case targets
        case defaultEditorBundleID
        case defaultProjectMountMode
        case defaultProjectAutoGitExclude
        case defaultProjectSyncMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.targets = try c.decodeIfPresent([AgentTarget].self, forKey: .targets) ?? AgentTarget.defaultRegistry()
        self.defaultEditorBundleID = try c.decodeIfPresent(String.self, forKey: .defaultEditorBundleID) ?? EditorAppOption.fallbackBundleID
        self.defaultProjectMountMode = try c.decodeIfPresent(ProjectMountMode.self, forKey: .defaultProjectMountMode) ?? .personalSymlink
        self.defaultProjectAutoGitExclude = try c.decodeIfPresent(Bool.self, forKey: .defaultProjectAutoGitExclude) ?? true
        self.defaultProjectSyncMode = try c.decodeIfPresent(ProjectSyncMode.self, forKey: .defaultProjectSyncMode) ?? .relativeSymlink
    }
}
