import Foundation
import Testing
@testable import SkillXCore

@Suite("Project Scope Models, Validators & Persistence")
struct ProjectScopeModelsTests {

    private func makeTempSandbox() throws -> (root: URL, paths: SkillXPaths) {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("skillx-proj-models-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let paths = SkillXPaths(homeDirectory: tmp)
        return (tmp, paths)
    }

    @Test("Backwards-compatible decoding of schema v1 settings.json populates project defaults")
    func v1SettingsDecoding() throws {
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "defaultEditorBundleID": "com.microsoft.VSCode",
          "targets": [
            {
              "id": "claude-code",
              "displayName": "Claude Code",
              "skillsPath": "~/.claude/skills",
              "supportsSymlinkMount": true,
              "isEnabled": true,
              "isCustom": false
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(SkillXSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.schemaVersion == 1)
        #expect(decoded.defaultEditorBundleID == "com.microsoft.VSCode")
        #expect(decoded.defaultProjectMountMode == .personalSymlink)
        #expect(decoded.defaultProjectAutoGitExclude == true)
        #expect(decoded.defaultProjectSyncMode == .relativeSymlink)
    }

    @Test("projects.json saves atomically with 0600 permissions and round-trips")
    func projectsPersistence0600() throws {
        let (tmp, paths) = try makeTempSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = SettingsAndProfileStore(paths: paths)
        let empty = try store.loadProjects()
        #expect(empty.projects.isEmpty)

        let projDir = tmp.appendingPathComponent("dev/my-app", isDirectory: true)
        try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)

        let ws = ProjectWorkspace(
            name: "my-app",
            rootPath: projDir.path,
            mountModeOverride: .repoCopy,
            syncModeOverride: .copy,
            autoGitExcludeOverride: false
        )
        let file = SkillXProjectsFile(
            schemaVersion: 1,
            lastActiveScopeKey: ws.scopeKey,
            projects: [ws]
        )
        try store.saveProjects(file)

        let attrs = try FileManager.default.attributesOfItem(atPath: paths.projectsFile.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        let loaded = try store.loadProjects()
        #expect(loaded.projects.count == 1)
        #expect(loaded.projects[0].name == "my-app")
        #expect(loaded.projects[0].mountModeOverride == .repoCopy)
        #expect(loaded.projects[0].syncModeOverride == .copy)
        #expect(loaded.projects[0].autoGitExcludeOverride == false)
        #expect(loaded.lastActiveScopeKey == ws.scopeKey)
    }

    @Test("RootPathValidator.validateProjectRoot enforces denylist, global agent dirs, and exact duplicates")
    func validateProjectRootRules() throws {
        let (tmp, paths) = try makeTempSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let validator = paths.rootValidator
        let validProj = tmp.appendingPathComponent("Projects/repo-a", isDirectory: true)
        let nestedProj = validProj.appendingPathComponent("packages/web", isDirectory: true)
        let claudeDir = tmp.appendingPathComponent(".claude", isDirectory: true)
        let sshDir = tmp.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedProj, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)

        // Forbidden roots
        #expect(throws: RootPathValidationError.self) {
            _ = try validator.validateProjectRoot(rawPath: "/")
        }
        #expect(throws: RootPathValidationError.self) {
            _ = try validator.validateProjectRoot(rawPath: "~")
        }
        #expect(throws: RootPathValidationError.self) {
            _ = try validator.validateProjectRoot(rawPath: "/Volumes")
        }
        #expect(throws: RootPathValidationError.self) {
            _ = try validator.validateProjectRoot(rawPath: "~/.ssh")
        }
        #expect(throws: RootPathValidationError.self) {
            _ = try validator.validateProjectRoot(rawPath: "~/.claude")
        }
        #expect(throws: RootPathValidationError.self) {
            _ = try validator.validateProjectRoot(rawPath: "~/.skillx")
        }
        #expect(throws: RootPathValidationError.self) {
            _ = try validator.validateProjectRoot(rawPath: "~/.agentkit")
        }

        // Valid project accepted
        let resolvedA = try validator.validateProjectRoot(rawPath: validProj.path)
        #expect(resolvedA.path == RootPathValidator.canonicalize(validProj).path)

        // Duplicate canonical root rejected
        #expect(throws: RootPathValidationError.duplicateProjectRoot(resolvedA.path)) {
            _ = try validator.validateProjectRoot(rawPath: validProj.path, againstExisting: [validProj.path])
        }

        // Nested monorepo sub-package permitted (Red-Team A2)
        let resolvedNested = try validator.validateProjectRoot(
            rawPath: nestedProj.path,
            againstExisting: [validProj.path]
        )
        #expect(resolvedNested.path == RootPathValidator.canonicalize(nestedProj).path)
    }

    @Test("validateProjectRelativeSkillsPath rejects traversal, absolute, backslash, and case-insensitive .git")
    func validateRelativeSkillsPath() throws {
        #expect(try RootPathValidator.validateProjectRelativeSkillsPath(".claude/skills") == ".claude/skills")
        #expect(try RootPathValidator.validateProjectRelativeSkillsPath(".agents/skills/") == ".agents/skills")

        let invalid = ["", "/abs/path", "~/home", "../escape", "a/../b", "a/./b", ".git/skills", ".GIT/skills", "foo\\bar", "-flag/skills"]
        for bad in invalid {
            #expect(throws: RootPathValidationError.self) {
                _ = try RootPathValidator.validateProjectRelativeSkillsPath(bad)
            }
        }
    }

    @Test("Default project agent registry has unique non-overlapping canonical paths")
    func defaultProjectRegistryNonOverlapping() throws {
        let (tmp, _) = try makeTempSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let targets = ProjectAgentTarget.defaultProjectRegistry()
        var pathsSeen = Set<String>()
        for target in targets {
            let validated = try RootPathValidator.validateProjectRelativeSkillsPath(target.relativeSkillsPath)
            let url = target.unresolvedURL(projectRoot: tmp)
            #expect(pathsSeen.insert(url.path).inserted, "Duplicate path \(validated)")
        }
        #expect(targets.count == 6)
    }

    @Test("Project-scope SkillRecord.primarySourceURL prefers project instance over libraryPath")
    func projectPrimarySourcePrefersRepoInstance() throws {
        let skillName = try SkillName("shared-skill")
        let repoURL = URL(fileURLWithPath: "/tmp/proj/.agents/skills/shared-skill")
        let libURL = URL(fileURLWithPath: "/tmp/home/.skillx/library/shared-skill")
        let inst = SkillInstance(
            agentId: "agents-shared",
            agentDisplayName: "Agents Shared",
            path: repoURL,
            resolvedPath: repoURL,
            mountState: .copy,
            ownership: .unmanagedLocal,
            skillMDHash: "abc",
            treeHash: "def",
            modifiedAt: nil,
            diskBytes: 100,
            scopeKey: "project:123",
            gitTrackingState: .tracked
        )
        let record = SkillRecord(
            name: skillName,
            displayName: "shared-skill",
            description: "Repo override",
            version: "1.0.0",
            ownership: .unmanagedLocal,
            libraryPath: libURL,
            instances: [inst],
            isDrifted: false,
            differingSiblingFiles: [],
            healthFindings: [],
            estimatedMetadataTokens: 40,
            totalDiskBytes: 100,
            hasSensitiveFiles: false,
            sensitiveFiles: [],
            frontmatter: nil,
            scopeKey: "project:123",
            shadowsGlobalSkill: true,
            isAvailableFromLibraryOnly: false,
            gitTrackingSummary: .tracked
        )
        #expect(record.primarySourceURL == repoURL)
        #expect(record.id == "project:123::shared-skill")
    }
}
