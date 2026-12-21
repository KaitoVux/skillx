import Foundation
import Testing
import SkillXCore

@Suite("Phase 1: Storage and Core Models")
struct StorageAndModelsTests {
    private func makeTempRoot() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("skillx-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    @Test("SkillName accepts valid names and rejects traversal / bad prefixes")
    func skillNameValidation() throws {
        let valid = ["ak-brainstorm", "clockify", "plannotator_review", "skill.v1", "A123"]
        for name in valid {
            let parsed = try SkillName(name)
            #expect(parsed.rawValue == name)
        }

        let invalid = [
            "",
            ".hidden",
            "-leading-dash",
            "../escape",
            "a/b",
            "a\\b",
            "bad..name",
            "bad\0null",
            "has space",
            String(repeating: "a", count: 65)
        ]
        for bad in invalid {
            #expect(throws: Error.self) {
                _ = try SkillName(bad)
            }
        }
    }

    @Test("OwnershipTier.isProtected covers all external tiers and leaves SkillX/Local mutable")
    func ownershipProtectionSemantics() {
        #expect(OwnershipTier.externalAgentKit(identity: "@agentkit/plan", kit: "engineer").isProtected)
        #expect(OwnershipTier.externalSkillsCLI(source: "vercel-labs/skills").isProtected)
        #expect(OwnershipTier.externalPlugin.isProtected)
        #expect(OwnershipTier.externalBuiltin.isProtected)
        #expect(OwnershipTier.externalDependentSymlink(by: "computer-use").isProtected)

        #expect(!OwnershipTier.skillXLibrary.isProtected)
        #expect(!OwnershipTier.unmanagedLocal.isProtected)
    }

    @Test("RootPathValidator blocks system, sensitive, agentkit, skillx, and overlapping roots")
    func rootPathValidatorDenylist() throws {
        let tempHome = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let paths = SkillXPaths(homeDirectory: tempHome)
        let validator = paths.rootValidator

        // Valid paths
        let claude = try validator.validate(rawPath: "~/.claude/skills")
        #expect(claude.path.hasSuffix(".claude/skills"))

        let custom = try validator.validate(
            rawPath: "~/my-custom-skills",
            againstExisting: ["~/.claude/skills"]
        )
        #expect(custom.path.hasSuffix("my-custom-skills"))

        // Forbidden paths
        let forbidden = [
            "",
            "relative/path",
            "/",
            "~",
            "/System/Library",
            "/usr/local/bin",
            "/etc",
            "/Library/Preferences",
            "~/.ssh",
            "~/.ssh/keys",
            "~/.gnupg",
            "~/.aws",
            "~/.agentkit",
            "~/.agentkit/state",
            "~/.skillx",
            "~/.skillx/library"
        ]
        for bad in forbidden {
            #expect(throws: RootPathValidationError.self) {
                _ = try validator.validate(rawPath: bad)
            }
        }

        // Overlapping root rejection (descendant and ancestor)
        #expect(throws: RootPathValidationError.self) {
            _ = try validator.validate(
                rawPath: "~/.claude/skills/nested",
                againstExisting: ["~/.claude/skills"]
            )
        }
        #expect(throws: RootPathValidationError.self) {
            _ = try validator.validate(
                rawPath: "~/.claude",
                againstExisting: ["~/.claude/skills"]
            )
        }
    }

    @Test("SkillXPaths creates 0700 dirs and SettingsAndProfileStore writes 0600 JSON files without state.json")
    func storagePermissionsAndRoundTrip() throws {
        let tempHome = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let paths = SkillXPaths(homeDirectory: tempHome)
        try paths.ensureDirectories()

        let fm = FileManager.default
        for dir in [paths.skillxRoot, paths.libraryDirectory, paths.backupsDirectory] {
            let attrs = try fm.attributesOfItem(atPath: dir.path)
            let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
            #expect(perms == 0o700)
        }

        let store = SettingsAndProfileStore(paths: paths)
        var settings = try store.loadSettings()
        #expect(settings.targets.count == 7)
        settings.defaultEditorBundleID = "com.microsoft.VSCode"
        try store.saveSettings(settings)

        let reloadedSettings = try store.loadSettings()
        #expect(reloadedSettings.defaultEditorBundleID == "com.microsoft.VSCode")

        var profilesFile = try store.loadProfiles()
        #expect(profilesFile.profiles.count == 1)
        #expect(profilesFile.profiles[0].name == "Default")

        let customProfile = SkillProfile(
            name: "Frontend Focus",
            mountsByAgent: ["claude-code": ["clockify", "my-skill"]]
        )
        profilesFile.profiles.append(customProfile)
        profilesFile.activeProfileId = customProfile.id
        try store.saveProfiles(profilesFile)

        let reloadedProfiles = try store.loadProfiles()
        #expect(reloadedProfiles.profiles.count == 2)
        #expect(reloadedProfiles.activeProfile?.name == "Frontend Focus")
        #expect(reloadedProfiles.activeProfile?.mountsByAgent["claude-code"] == ["clockify", "my-skill"])

        for jsonFile in [paths.settingsFile, paths.profilesFile] {
            let attrs = try fm.attributesOfItem(atPath: jsonFile.path)
            let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
            #expect(perms == 0o600)
        }

        // Verify no state.json shadow state file is created
        #expect(!fm.fileExists(atPath: paths.skillxRoot.appendingPathComponent("state.json").path))
    }
}
