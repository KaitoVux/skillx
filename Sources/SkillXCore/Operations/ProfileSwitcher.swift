import Foundation

public struct ProfileSwitchConflict: Identifiable, Hashable, Sendable {
    public let id: String
    public let skillName: String
    public let agentId: String
    public let path: URL

    public init(skillName: String, agentId: String, path: URL) {
        self.id = "\(agentId)::\(skillName)"
        self.skillName = skillName
        self.agentId = agentId
        self.path = path
    }
}

public struct ProfileSwitchResult: Sendable {
    public let profileName: String
    public let mountedCount: Int
    public let unmountedCount: Int
    public let skippedConflicts: [ProfileSwitchConflict]

    public init(
        profileName: String,
        mountedCount: Int,
        unmountedCount: Int,
        skippedConflicts: [ProfileSwitchConflict]
    ) {
        self.profileName = profileName
        self.mountedCount = mountedCount
        self.unmountedCount = unmountedCount
        self.skippedConflicts = skippedConflicts
    }
}

/// Manages `SkillProfile` CRUD and applies profiles strictly to `skillx-managed` skills,
/// never touching AgentKit (`ak`) or other external read-only skills (Red-Team F6/F7).
public struct ProfileSwitcher: Sendable {
    public let paths: SkillXPaths
    private let store: SettingsAndProfileStore
    private let mounter: SymlinkMounter
    private let guardChecker: PreflightGuard

    public init(paths: SkillXPaths) {
        self.paths = paths
        self.store = SettingsAndProfileStore(paths: paths)
        self.mounter = SymlinkMounter(paths: paths)
        self.guardChecker = PreflightGuard(paths: paths)
    }

    // MARK: - Profile CRUD

    public func createProfile(
        name: String,
        mountsByAgent: [String: Set<String>] = [:],
        activate: Bool = false
    ) throws -> SkillXProfilesFile {
        var file = try store.loadProfiles()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = SkillProfile(
            name: trimmed.isEmpty ? "Untitled Profile" : trimmed,
            mountsByAgent: mountsByAgent
        )
        file.profiles.append(profile)
        if activate {
            file.activeProfileId = profile.id
        }
        try store.saveProfiles(file)
        return file
    }

    public func renameProfile(id: UUID, newName: String) throws -> SkillXProfilesFile {
        var file = try store.loadProfiles()
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return file }
        if let idx = file.profiles.firstIndex(where: { $0.id == id }) {
            file.profiles[idx].name = trimmed
            file.profiles[idx].updatedAt = Date()
            try store.saveProfiles(file)
        }
        return file
    }

    public func deleteProfile(id: UUID) throws -> SkillXProfilesFile {
        var file = try store.loadProfiles()
        guard file.profiles.count > 1 else { return file }
        file.profiles.removeAll { $0.id == id }
        if file.activeProfileId == id, let first = file.profiles.first {
            file.activeProfileId = first.id
        }
        try store.saveProfiles(file)
        return file
    }

    /// Captures current `skillx-managed` symlink mounts into a new or updated profile.
    public func captureCurrentMounts(from skills: [SkillRecord]) -> [String: Set<String>] {
        var mounts: [String: Set<String>] = [:]
        for skill in skills where skill.ownership.isSkillXManaged && !skill.isProtected {
            for inst in skill.agentInstances {
                if case .symlink = inst.mountState {
                    mounts[inst.agentId, default: []].insert(skill.name.rawValue)
                }
            }
        }
        return mounts
    }

    public func saveCurrentMountsAsProfile(
        name: String,
        skills: [SkillRecord],
        activate: Bool = true
    ) throws -> SkillXProfilesFile {
        let mounts = captureCurrentMounts(from: skills)
        return try createProfile(name: name, mountsByAgent: mounts, activate: activate)
    }

    /// Updates the active profile's recorded mount state after a single-agent toggle.
    public func recordMountChange(
        skillName: String,
        agentId: String,
        isMounted: Bool
    ) throws -> SkillXProfilesFile {
        var file = try store.loadProfiles()
        if let idx = file.profiles.firstIndex(where: { $0.id == file.activeProfileId }) {
            var set = file.profiles[idx].mountsByAgent[agentId] ?? []
            if isMounted {
                set.insert(skillName)
            } else {
                set.remove(skillName)
            }
            file.profiles[idx].mountsByAgent[agentId] = set
            file.profiles[idx].updatedAt = Date()
            try store.saveProfiles(file)
        }
        return file
    }

    /// Removes all references to `skillName` across profiles (e.g. after Safe Delete).
    public func removeSkillFromAllProfiles(skillName: String) throws -> SkillXProfilesFile {
        var file = try store.loadProfiles()
        var changed = false
        for idx in file.profiles.indices {
            for agentId in Array(file.profiles[idx].mountsByAgent.keys) {
                if file.profiles[idx].mountsByAgent[agentId]?.remove(skillName) != nil {
                    changed = true
                }
            }
            if changed {
                file.profiles[idx].updatedAt = Date()
            }
        }
        if changed {
            try store.saveProfiles(file)
        }
        return file
    }

    // MARK: - Apply Profile (SkillX-Managed Only, Single Live Scan + Rollback — Review #6)

    /// Applies `profile` across all enabled symlink-capable targets strictly for `skillx-managed` skills.
    /// Runs ONE live fail-closed scan up front (instead of O(agents × skills) rescans), skips no-ops,
    /// reports loose-copy / external-symlink conflicts cleanly, and rolls back if any write throws.
    public func applyProfile(
        _ profile: SkillProfile,
        skills _: [SkillRecord] = [],
        targets: [AgentTarget]
    ) throws -> ProfileSwitchResult {
        // 1. ONE live fail-closed scan across ALL registered targets (including disabled roots & reverse symlinks)
        let allEnabled = targets.map { t -> AgentTarget in
            var copy = t
            copy.isEnabled = true
            return copy
        }
        let scanner = DirectoryScanner(paths: paths)
        let liveScan = scanner.scan(targets: allEnabled)
        if !liveScan.lockfileErrors.isEmpty {
            throw GuardError.lockfileUnreadable(liveScan.lockfileErrors)
        }

        let managedSkills = liveScan.skills.filter {
            $0.ownership.isSkillXManaged && !$0.isProtected && $0.libraryPath != nil
        }
        let enabledTargets = targets.filter { $0.isEnabled && $0.supportsSymlinkMount }

        var mountedCount = 0
        var unmountedCount = 0
        var conflicts: [ProfileSwitchConflict] = []
        var undoActions: [() -> Void] = []

        do {
            for target in enabledTargets {
                let desiredNames = profile.mountsByAgent[target.id] ?? []

                for skill in managedSkills {
                    let shouldMount = desiredNames.contains(skill.name.rawValue)
                    let currentlyMountedSymlink = skill.agentInstances.contains { inst in
                        inst.agentId == target.id && {
                            if case .symlink = inst.mountState { return true }
                            return false
                        }()
                    }
                    let currentlyAbsent = !skill.agentInstances.contains { $0.agentId == target.id }

                    // Skip no-ops cleanly before touching disk
                    if shouldMount && currentlyMountedSymlink { continue }
                    if !shouldMount && currentlyAbsent { continue }

                    if shouldMount {
                        let outcome = try mounter.mount(
                            skillName: skill.name,
                            target: target,
                            allTargets: targets,
                            preverifiedMutable: true
                        )
                        switch outcome {
                        case .mounted(let mountURL):
                            mountedCount += 1
                            undoActions.append {
                                try? PreflightGuard.unlinkSymlink(at: mountURL)
                            }
                        case .conflictWithLocalCopy(let url):
                            conflicts.append(ProfileSwitchConflict(
                                skillName: skill.name.rawValue,
                                agentId: target.id,
                                path: url
                            ))
                        case .alreadyInDesiredState, .unmounted:
                            break
                        }
                    } else {
                        let libDest = paths.libraryDirectory.appendingPathComponent(skill.name.rawValue, isDirectory: true).path
                        let outcome = try mounter.unmount(
                            skillName: skill.name,
                            target: target,
                            allTargets: targets,
                            preverifiedMutable: true
                        )
                        switch outcome {
                        case .unmounted(let mountURL):
                            unmountedCount += 1
                            undoActions.append {
                                try? FileManager.default.createSymbolicLink(atPath: mountURL.path, withDestinationPath: libDest)
                            }
                        case .conflictWithLocalCopy(let url):
                            conflicts.append(ProfileSwitchConflict(
                                skillName: skill.name.rawValue,
                                agentId: target.id,
                                path: url
                            ))
                        case .alreadyInDesiredState, .mounted:
                            break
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

        // Persist activeProfileId
        var file = try store.loadProfiles()
        if file.profiles.contains(where: { $0.id == profile.id }) {
            file.activeProfileId = profile.id
            try store.saveProfiles(file)
        }

        return ProfileSwitchResult(
            profileName: profile.name,
            mountedCount: mountedCount,
            unmountedCount: unmountedCount,
            skippedConflicts: conflicts
        )
    }
}
