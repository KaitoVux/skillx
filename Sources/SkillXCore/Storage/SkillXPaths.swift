import Foundation

// MARK: - SkillXPaths

/// Manages `~/.skillx/` directory layout and external lockfile locations with injectable
/// roots so tests never touch the developer's real home directory.
public struct SkillXPaths: Hashable, Sendable {
    public let homeDirectory: URL
    public let skillxRoot: URL

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        skillxRoot: URL? = nil
    ) {
        let canonicalHome = RootPathValidator.canonicalize(homeDirectory)
        self.homeDirectory = canonicalHome
        if let skillxRoot {
            self.skillxRoot = RootPathValidator.canonicalize(skillxRoot)
        } else {
            self.skillxRoot = RootPathValidator.canonicalize(
                canonicalHome.appendingPathComponent(".skillx", isDirectory: true)
            )
        }
    }

    public var libraryDirectory: URL {
        skillxRoot.appendingPathComponent("library", isDirectory: true)
    }

    public var backupsDirectory: URL {
        skillxRoot.appendingPathComponent("backups", isDirectory: true)
    }

    public var profilesFile: URL {
        skillxRoot.appendingPathComponent("profiles.json", isDirectory: false)
    }

    public var settingsFile: URL {
        skillxRoot.appendingPathComponent("settings.json", isDirectory: false)
    }

    public var projectsFile: URL {
        skillxRoot.appendingPathComponent("projects.json", isDirectory: false)
    }

    // External read-only manager lockfiles
    public var agentKitStateDirectory: URL {
        homeDirectory.appendingPathComponent(".agentkit/state", isDirectory: true)
    }

    public var agentKitSkillLockFile: URL {
        agentKitStateDirectory.appendingPathComponent("skill-lock.json", isDirectory: false)
    }

    public var agentKitProjectionsDirectory: URL {
        agentKitStateDirectory.appendingPathComponent("skill-projections", isDirectory: true)
    }

    public var agentsDirectory: URL {
        homeDirectory.appendingPathComponent(".agents", isDirectory: true)
    }

    public var agentsSkillsLockFile: URL {
        agentsDirectory.appendingPathComponent(".skill-lock.json", isDirectory: false)
    }

    public var rootValidator: RootPathValidator {
        RootPathValidator(homeDirectory: homeDirectory, skillxRoot: skillxRoot)
    }

    /// Creates `~/.skillx/`, `library/`, and `backups/` with strict POSIX `0700` permissions (Red-Team F1).
    public func ensureDirectories(fileManager: FileManager = .default) throws {
        let dirs = [skillxRoot, libraryDirectory, backupsDirectory]
        for dir in dirs {
            if !fileManager.fileExists(atPath: dir.path) {
                try fileManager.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
    }
}

// MARK: - SettingsAndProfileStore

/// Atomic `0600` JSON persistence for `profiles.json` and `settings.json` strictly inside `~/.skillx/`.
/// Never creates an unused `state.json` shadow state (Red-Team F6).
public struct SettingsAndProfileStore: Sendable {
    public let paths: SkillXPaths

    public init(paths: SkillXPaths) {
        self.paths = paths
    }

    // MARK: Settings

    public func loadSettings() throws -> SkillXSettings {
        let fm = FileManager.default
        guard fm.fileExists(atPath: paths.settingsFile.path) else {
            let defaults = SkillXSettings()
            try saveSettings(defaults)
            return defaults
        }
        let data = try Data(contentsOf: paths.settingsFile)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SkillXSettings.self, from: data)
    }

    public func saveSettings(_ settings: SkillXSettings) throws {
        try paths.ensureDirectories()
        try writeAtomicJSON(settings, to: paths.settingsFile)
    }

    // MARK: Profiles

    public func loadProfiles() throws -> SkillXProfilesFile {
        let fm = FileManager.default
        guard fm.fileExists(atPath: paths.profilesFile.path) else {
            let seeded = SkillXProfilesFile.defaultSeed()
            try saveProfiles(seeded)
            return seeded
        }
        let data = try Data(contentsOf: paths.profilesFile)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var file = try decoder.decode(SkillXProfilesFile.self, from: data)
        if file.profiles.isEmpty {
            let seeded = SkillXProfilesFile.defaultSeed()
            try saveProfiles(seeded)
            return seeded
        }
        if !file.profiles.contains(where: { $0.id == file.activeProfileId }) {
            file.activeProfileId = file.profiles[0].id
            try saveProfiles(file)
        }
        return file
    }

    public func saveProfiles(_ profilesFile: SkillXProfilesFile) throws {
        try paths.ensureDirectories()
        try writeAtomicJSON(profilesFile, to: paths.profilesFile)
    }

    // MARK: Projects

    public func loadProjects() throws -> SkillXProjectsFile {
        let fm = FileManager.default
        guard fm.fileExists(atPath: paths.projectsFile.path) else {
            return SkillXProjectsFile.empty()
        }
        let data = try Data(contentsOf: paths.projectsFile)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SkillXProjectsFile.self, from: data)
    }

    public func saveProjects(_ projectsFile: SkillXProjectsFile) throws {
        try paths.ensureDirectories()
        try writeAtomicJSON(projectsFile, to: paths.projectsFile)
    }

    // MARK: Atomic 0600 Write

    private func writeAtomicJSON<T: Encodable>(_ value: T, to destination: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)

        let dir = destination.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".\(destination.lastPathComponent).tmp-\(UUID().uuidString)")
        let fm = FileManager.default

        // Create temp file with 0600 permissions before writing bytes
        fm.createFile(
            atPath: tempURL.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        )
        do {
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: destination)
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }
}
