import Foundation
import Testing
import SkillXCore

@Suite("Phase 3: Safe Operations, Git Versioning & Zero-Conflict Invariance")
struct SafeOperationsAndGitTests {
    private func makeTempHome() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("skillx-p3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func writeText(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: url)
    }

    private func makeTargets() -> [AgentTarget] {
        [
            AgentTarget(id: "claude-code", displayName: "Claude Code", skillsPath: "~/.claude/skills"),
            AgentTarget(id: "agents-shared", displayName: "Agents Shared", skillsPath: "~/.agents/skills"),
            AgentTarget(id: "codex", displayName: "Codex", skillsPath: "~/.codex/skills")
        ]
    }

    @Test("PreflightGuard fails CLOSED on corrupted skill-lock.json and rejects protected ak-* and reverse-linked targets")
    func preflightGuardFailClosedAndReverseSymlink() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let paths = SkillXPaths(homeDirectory: home)
        let targets = makeTargets()
        let claudeRoot = home.appendingPathComponent(".claude/skills", isDirectory: true)
        let agentsRoot = home.appendingPathComponent(".agents/skills", isDirectory: true)

        // Setup ak-brainstorm + skill-lock.json
        try writeText("---\nname: ak-brainstorm\ndescription: AK skill\n---\nBody", to: claudeRoot.appendingPathComponent("ak-brainstorm/SKILL.md"))
        try writeText("""
        {"generation":2,"packages":[{"aliases":["ak-brainstorm"],"identity":"@agentkit/brainstorm","sources":[{"kit":"engineer"}]}]}
        """, to: paths.agentKitSkillLockFile)

        // Setup reverse-symlink target orca-computer-use <- computer-use
        try writeText("---\nname: orca-computer-use\ndescription: Target\n---\nBody", to: agentsRoot.appendingPathComponent("orca-computer-use/SKILL.md"))
        try FileManager.default.createSymbolicLink(
            atPath: agentsRoot.appendingPathComponent("computer-use").path,
            withDestinationPath: "orca-computer-use"
        )
        try writeText("""
        {"version":3,"skills":{"computer-use":{"source":"orca/computer-use"}}}
        """, to: paths.agentsSkillsLockFile)

        // Setup unmanaged local skill
        try writeText("---\nname: my-local\ndescription: Local\n---\nBody", to: claudeRoot.appendingPathComponent("my-local/SKILL.md"))

        let guardChecker = PreflightGuard(paths: paths)

        // 1. ak-brainstorm MUST be rejected
        #expect(throws: GuardError.self) {
            try guardChecker.verifyMutable(skillName: try SkillName("ak-brainstorm"), allTargets: targets)
        }

        // 2. orca-computer-use MUST be rejected via reverse-symlink dependency
        #expect(throws: GuardError.self) {
            try guardChecker.verifyMutable(skillName: try SkillName("orca-computer-use"), allTargets: targets)
        }

        // 3. my-local is mutable when lockfiles are valid
        try guardChecker.verifyMutable(skillName: try SkillName("my-local"), allTargets: targets)

        // 4. Corrupt skill-lock.json -> EVEN my-local MUST be blocked (fail-closed!)
        try writeText("{ corrupt", to: paths.agentKitSkillLockFile)
        #expect(throws: GuardError.self) {
            try guardChecker.verifyMutable(skillName: try SkillName("my-local"), allTargets: targets)
        }
    }

    @Test("MoveToLibrary dereferences relative symlinks, excludes .env from Git, strips nested .git, backs up real dirs, and rolls back on failure")
    func moveToLibrarySecretProtectionAndRollback() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let paths = SkillXPaths(homeDirectory: home)
        let targets = makeTargets()
        let claudeRoot = home.appendingPathComponent(".claude/skills", isDirectory: true)
        let agentsRoot = home.appendingPathComponent(".agents/skills", isDirectory: true)

        // Real skill in agentsRoot with .env secret + nested .git
        let realSkillDir = agentsRoot.appendingPathComponent("clockify", isDirectory: true)
        try writeText("---\nname: clockify\ndescription: Time tracking\nmetadata:\n  version: \"1.0.0\"\n---\n# Clockify\n", to: realSkillDir.appendingPathComponent("SKILL.md"))
        try writeText("CLOCKIFY_API_KEY=super-secret-value\n", to: realSkillDir.appendingPathComponent(".env"))
        try writeText("ref: refs/heads/main\n", to: realSkillDir.appendingPathComponent(".git/HEAD"))

        // Relative symlink in claudeRoot -> ../../.agents/skills/clockify
        try FileManager.default.createDirectory(at: claudeRoot, withIntermediateDirectories: true)
        let claudeLink = claudeRoot.appendingPathComponent("clockify", isDirectory: true)
        try FileManager.default.createSymbolicLink(
            atPath: claudeLink.path,
            withDestinationPath: "../../.agents/skills/clockify"
        )

        let moveOp = MoveToLibraryOperation(paths: paths)
        let gitService = GitHistoryService(paths: paths)
        let skillName = try SkillName("clockify")

        // Plan using the relative symlink as canonicalSource!
        let plan = try moveOp.plan(
            skillName: skillName,
            canonicalSource: claudeLink,
            targetAgentIds: ["claude-code", "agents-shared"],
            allTargets: targets
        )
        #expect(plan.hasSecretWarning)
        #expect(plan.sensitiveFiles.contains(".env"))

        // Test rollback on injected mid-flight error first!
        struct SimulatedFailure: Error {}
        await #expect(throws: SimulatedFailure.self) {
            try await moveOp.execute(plan, allTargets: targets, gitService: gitService) {
                throw SimulatedFailure()
            }
        }
        // After rollback: original real dir and original symlink are intact, library does not contain clockify
        #expect(FileManager.default.fileExists(atPath: realSkillDir.appendingPathComponent("SKILL.md").path))
        #expect(PreflightGuard.inspectPath(claudeLink).isSymlink)
        #expect(!FileManager.default.fileExists(atPath: paths.libraryDirectory.appendingPathComponent("clockify").path))

        // Now execute for real
        try await moveOp.execute(plan, allTargets: targets, gitService: gitService)

        let libSkill = paths.libraryDirectory.appendingPathComponent("clockify", isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: libSkill.appendingPathComponent("SKILL.md").path))
        // Nested .git stripped
        #expect(!FileManager.default.fileExists(atPath: libSkill.appendingPathComponent(".git").path))
        // Both agents are now symlinks pointing to ~/.skillx/library/clockify
        #expect(RootPathValidator.canonicalize(claudeLink).path == RootPathValidator.canonicalize(libSkill).path)
        #expect(RootPathValidator.canonicalize(realSkillDir).path == RootPathValidator.canonicalize(libSkill).path)
        #expect(PreflightGuard.inspectPath(realSkillDir).isSymlink)

        // Verify .env was NEVER committed to ~/.skillx/library/.git (Red-Team F1)
        if await gitService.isGitAvailable() {
            let history = try await gitService.listHistory(skillName: skillName)
            #expect(!history.isEmpty)
            let trackedCheck = Process()
            trackedCheck.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            trackedCheck.arguments = ["ls-files"]
            trackedCheck.currentDirectoryURL = paths.libraryDirectory
            let pipe = Pipe()
            trackedCheck.standardOutput = pipe
            try trackedCheck.run()
            let trackedOut = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            trackedCheck.waitUntilExit()
            #expect(trackedOut.contains("clockify/SKILL.md"))
            #expect(!trackedOut.contains(".env"))
        }
    }

    @Test("GitHistoryService saves snapshots, removes post-commit ghost files on restore, preserves dirty edits & .env")
    func gitHistoryGhostFileFreeRestore() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let paths = SkillXPaths(homeDirectory: home)
        let gitService = GitHistoryService(paths: paths)
        guard await gitService.isGitAvailable() else { return }

        let skillName = try SkillName("my-skill")
        let skillDir = paths.libraryDirectory.appendingPathComponent("my-skill", isDirectory: true)
        try writeText("---\nname: my-skill\ndescription: v1\nmetadata:\n  version: \"1.0.0\"\n---\nOriginal body\n", to: skillDir.appendingPathComponent("SKILL.md"))
        try writeText("TOKEN=keep-secret\n", to: skillDir.appendingPathComponent(".env"))

        let snap1 = try #require(try await gitService.saveSnapshot(skillName: skillName, version: "1.0.0", message: "Initial v1.0.0"))

        // Add a new file in v1.0.1 + modify SKILL.md
        try writeText("---\nname: my-skill\ndescription: v2\nmetadata:\n  version: \"1.0.0\"\n---\nUpdated body\n", to: skillDir.appendingPathComponent("SKILL.md"))
        try writeText("print('extra')\n", to: skillDir.appendingPathComponent("scripts/extra.py"))
        _ = try await gitService.saveSnapshot(skillName: skillName, version: "1.0.1", message: "Added extra script")

        // Also leave an uncommitted dirty edit + untracked ghost file before restoring snap1
        try writeText("print('dirty')\n", to: skillDir.appendingPathComponent("scripts/dirty-ghost.py"))

        let restored = try await gitService.restoreSnapshot(skillName: skillName, commit: snap1.id)
        #expect(restored.message.contains("Restored"))

        // Ghost files from v1.0.1 and dirty work MUST be gone!
        #expect(!FileManager.default.fileExists(atPath: skillDir.appendingPathComponent("scripts/extra.py").path))
        #expect(!FileManager.default.fileExists(atPath: skillDir.appendingPathComponent("scripts/dirty-ghost.py").path))
        // SKILL.md reverted to v1.0.0
        let restoredText = try String(contentsOf: skillDir.appendingPathComponent("SKILL.md"), encoding: .utf8)
        #expect(restoredText.contains("Original body"))
        // Ignored .env preserved on disk!
        #expect(FileManager.default.fileExists(atPath: skillDir.appendingPathComponent(".env").path))

        // History contains: Restored, Auto-snapshot before restore, v1.0.1, v1.0.0
        let history = try await gitService.listHistory(skillName: skillName)
        #expect(history.count >= 4)
        #expect(history.contains { $0.message.contains("Auto-snapshot") })
    }

    @Test("Zero-Conflict SHA-256 Invariance Suite: Move, Mount, Profile Switch, Detach & Safe Delete leave ak-* and reverse-linked files 100% untouched")
    func zeroConflictSha256Invariance() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let paths = SkillXPaths(homeDirectory: home)
        let targets = makeTargets()
        let claudeRoot = home.appendingPathComponent(".claude/skills", isDirectory: true)
        let agentsRoot = home.appendingPathComponent(".agents/skills", isDirectory: true)
        let codexRoot = home.appendingPathComponent(".codex/skills", isDirectory: true)

        // 1. Seed protected ak-* skills across Claude & Agents
        let akSkillClaude = claudeRoot.appendingPathComponent("ak-cook", isDirectory: true)
        let akSkillAgents = agentsRoot.appendingPathComponent("ak-cook", isDirectory: true)
        try writeText("---\nname: ak-cook\ndescription: AgentKit Cook\n---\nDO NOT TOUCH", to: akSkillClaude.appendingPathComponent("SKILL.md"))
        try writeText("---\nname: ak-cook\ndescription: AgentKit Cook\n---\nDO NOT TOUCH", to: akSkillAgents.appendingPathComponent("SKILL.md"))
        try writeText("""
        {"generation":2,"packages":[{"aliases":["ak-cook"],"identity":"@agentkit/cook","sources":[{"kit":"engineer"}]}]}
        """, to: paths.agentKitSkillLockFile)

        // 2. Seed reverse-linked npx skills target
        let orcaDir = agentsRoot.appendingPathComponent("orca-computer-use", isDirectory: true)
        try writeText("---\nname: orca-computer-use\ndescription: Orca GUI\n---\nPROTECTED", to: orcaDir.appendingPathComponent("SKILL.md"))
        try FileManager.default.createSymbolicLink(
            atPath: agentsRoot.appendingPathComponent("computer-use").path,
            withDestinationPath: "orca-computer-use"
        )
        try writeText("""
        {"version":3,"skills":{"computer-use":{"source":"orca/computer-use"}}}
        """, to: paths.agentsSkillsLockFile)

        // Record BEFORE SHA-256 hashes of all protected directories
        let analyzer = DriftAnalyzer()
        let beforeHashes = [
            analyzer.computeDirectoryManifest(at: akSkillClaude).treeHash,
            analyzer.computeDirectoryManifest(at: akSkillAgents).treeHash,
            analyzer.computeDirectoryManifest(at: orcaDir).treeHash
        ]

        // 3. Seed an unmanaged user skill and run FULL lifecycle: Move -> Mount -> Profile Switch -> Detach -> Move -> SafeDelete
        let userSkill = claudeRoot.appendingPathComponent("custom-notes", isDirectory: true)
        try writeText("---\nname: custom-notes\ndescription: Personal helper\n---\nNotes body", to: userSkill.appendingPathComponent("SKILL.md"))

        let gitService = GitHistoryService(paths: paths)
        let moveOp = MoveToLibraryOperation(paths: paths)
        let mounter = SymlinkMounter(paths: paths)
        let switcher = ProfileSwitcher(paths: paths)
        let scanner = DirectoryScanner(paths: paths)
        let skillName = try SkillName("custom-notes")

        // Move to Library + mount in Claude & Codex
        let movePlan = try moveOp.plan(
            skillName: skillName,
            canonicalSource: userSkill,
            targetAgentIds: ["claude-code", "codex"],
            allTargets: targets
        )
        try await moveOp.execute(movePlan, allTargets: targets, gitService: gitService)
        #expect(PreflightGuard.inspectPath(codexRoot.appendingPathComponent("custom-notes")).isSymlink)

        // Apply minimal profile (unmounts custom-notes from codex)
        let minimalProfile = SkillProfile(name: "Minimal", mountsByAgent: ["claude-code": ["custom-notes"]])
        _ = try switcher.createProfile(name: "Minimal", mountsByAgent: minimalProfile.mountsByAgent)
        let scanMid = scanner.scan(targets: targets)
        let switchRes = try switcher.applyProfile(minimalProfile, skills: scanMid.skills, targets: targets)
        #expect(switchRes.unmountedCount == 1)
        #expect(!PreflightGuard.inspectPath(codexRoot.appendingPathComponent("custom-notes")).exists)

        // Re-mount codex, then Safe Delete (even if codex is disabled in UI!)
        _ = try mounter.mount(skillName: skillName, target: targets[2], allTargets: targets)
        var targetsWithDisabledCodex = targets
        targetsWithDisabledCodex[2].isEnabled = false

        let trashBox = home.appendingPathComponent(".test-trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trashBox, withIntermediateDirectories: true)
        let deleteOp = SafeDeleteOperation(paths: paths) { url in
            let dest = trashBox.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: dest)
            return dest
        }

        let deletePlan = try deleteOp.plan(skillName: skillName, allTargets: targetsWithDisabledCodex)
        try await deleteOp.execute(deletePlan, allTargets: targetsWithDisabledCodex, gitService: gitService)

        // Zero broken symlinks left anywhere (including disabled codex!)
        #expect(!PreflightGuard.inspectPath(claudeRoot.appendingPathComponent("custom-notes")).exists)
        #expect(!PreflightGuard.inspectPath(codexRoot.appendingPathComponent("custom-notes")).exists)
        #expect(!PreflightGuard.inspectPath(paths.libraryDirectory.appendingPathComponent("custom-notes")).exists)

        // Verify AFTER SHA-256 hashes of all protected directories are 100% identical!
        let afterHashes = [
            analyzer.computeDirectoryManifest(at: akSkillClaude).treeHash,
            analyzer.computeDirectoryManifest(at: akSkillAgents).treeHash,
            analyzer.computeDirectoryManifest(at: orcaDir).treeHash
        ]
        #expect(beforeHashes == afterHashes)
    }

    @Test("Review regression: dangling escaping symlink is rejected by PreflightGuard and flagged by buildFileTree")
    func danglingEscapingSymlinkBlocked() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let paths = SkillXPaths(homeDirectory: home)
        let skillDir = home.appendingPathComponent(".claude/skills/escape-test", isDirectory: true)
        try writeText("---\nname: escape-test\ndescription: Test\n---\nBody", to: skillDir.appendingPathComponent("SKILL.md"))

        // Dangling symlink pointing outside skillDir (target does not exist yet!)
        let danglingLink = skillDir.appendingPathComponent("future-leak")
        try FileManager.default.createSymbolicLink(
            atPath: danglingLink.path,
            withDestinationPath: "../../../.ssh/future-key"
        )

        let guardChecker = PreflightGuard(paths: paths)
        #expect(throws: GuardError.self) {
            try guardChecker.verifyNoEscapingInternalSymlinks(in: skillDir, skillName: try SkillName("escape-test"))
        }

        let scanner = DirectoryScanner(paths: paths)
        let tree = scanner.buildFileTree(at: skillDir)
        let leakNode = tree.children?.first { $0.name == "future-leak" }
        #expect(leakNode?.isEscapingSymlink == true)
    }

    @Test("Review regression: SymlinkMounter protects unrelated user symlinks and SafeDelete cleans symlinks to local real copies")
    func unrelatedUserSymlinkProtectedAndLocalSymlinkCleaned() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let paths = SkillXPaths(homeDirectory: home)
        try paths.ensureDirectories()
        let targets = makeTargets()

        let claudeRoot = home.appendingPathComponent(".claude/skills", isDirectory: true)
        let codexRoot = home.appendingPathComponent(".codex/skills", isDirectory: true)
        let repoSkill = home.appendingPathComponent("work/repo/my-dev-skill", isDirectory: true)
        try writeText("---\nname: my-dev-skill\ndescription: Repo copy\n---\nRepo", to: repoSkill.appendingPathComponent("SKILL.md"))

        let libSkill = paths.libraryDirectory.appendingPathComponent("my-dev-skill", isDirectory: true)
        try writeText("---\nname: my-dev-skill\ndescription: Lib copy\n---\nLib", to: libSkill.appendingPathComponent("SKILL.md"))

        // Unrelated user symlink in codexRoot -> ~/work/repo/my-dev-skill
        try FileManager.default.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        let externalUserLink = codexRoot.appendingPathComponent("my-dev-skill")
        try FileManager.default.createSymbolicLink(atPath: externalUserLink.path, withDestinationPath: repoSkill.path)

        let mounter = SymlinkMounter(paths: paths)
        let skillName = try SkillName("my-dev-skill")

        // Neither mount nor unmount may silently destroy the unrelated user symlink!
        let mountOutcome = try mounter.mount(skillName: skillName, target: targets[2], allTargets: targets)
        if case .conflictWithLocalCopy(let conflictURL) = mountOutcome {
            #expect(conflictURL.path == externalUserLink.path)
        } else {
            Issue.record("Expected conflictWithLocalCopy on mount, got \(mountOutcome)")
        }
        let unmountOutcome = try mounter.unmount(skillName: skillName, target: targets[2], allTargets: targets)
        if case .conflictWithLocalCopy(let conflictURL) = unmountOutcome {
            #expect(conflictURL.path == externalUserLink.path)
        } else {
            Issue.record("Expected conflictWithLocalCopy on unmount, got \(unmountOutcome)")
        }
        #expect(PreflightGuard.inspectPath(externalUserLink).exists)

        // SafeDelete of an unmanaged local skill cleans symlinks pointing to that local real dir
        let localDir = claudeRoot.appendingPathComponent("local-only", isDirectory: true)
        try writeText("---\nname: local-only\ndescription: Local\n---\nBody", to: localDir.appendingPathComponent("SKILL.md"))
        let aliasLink = codexRoot.appendingPathComponent("local-alias")
        try FileManager.default.createSymbolicLink(atPath: aliasLink.path, withDestinationPath: localDir.path)

        let trashBox = home.appendingPathComponent(".test-trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trashBox, withIntermediateDirectories: true)
        let deleteOp = SafeDeleteOperation(paths: paths) { url in
            let dest = trashBox.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: dest)
            return dest
        }
        let gitService = GitHistoryService(paths: paths)
        let delPlan = try deleteOp.plan(skillName: try SkillName("local-only"), allTargets: targets)
        try await deleteOp.execute(delPlan, allTargets: targets, gitService: gitService)
        #expect(!PreflightGuard.inspectPath(localDir).exists)
        #expect(!PreflightGuard.inspectPath(aliasLink).exists)
    }

    @Test("Review regression: GitHistoryService.restoreSnapshot validates commit contains skill before modifying working tree")
    func gitRestoreRejectsInvalidTargetCommitWithoutDataLoss() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let paths = SkillXPaths(homeDirectory: home)
        let gitService = GitHistoryService(paths: paths)
        guard await gitService.isGitAvailable() else { return }

        // First commit creates only skill-a
        let skillA = try SkillName("skill-a")
        let dirA = paths.libraryDirectory.appendingPathComponent("skill-a", isDirectory: true)
        try writeText("---\nname: skill-a\ndescription: A\n---\nA", to: dirA.appendingPathComponent("SKILL.md"))
        let commitAOnly = try #require(try await gitService.saveSnapshot(skillName: skillA, version: "1.0.0", message: "Init A"))

        // Second commit creates skill-b
        let skillB = try SkillName("skill-b")
        let dirB = paths.libraryDirectory.appendingPathComponent("skill-b", isDirectory: true)
        try writeText("---\nname: skill-b\ndescription: B\n---\nKeep me safe!", to: dirB.appendingPathComponent("SKILL.md"))
        _ = try await gitService.saveSnapshot(skillName: skillB, version: "1.0.0", message: "Init B")

        // Attempting to restore skill-b from commitAOnly MUST fail AND leave skill-b intact on disk!
        await #expect(throws: GitHistoryError.self) {
            _ = try await gitService.restoreSnapshot(skillName: skillB, commit: commitAOnly.id)
        }
        let stillThere = try String(contentsOf: dirB.appendingPathComponent("SKILL.md"), encoding: .utf8)
        #expect(stillThere.contains("Keep me safe!"))
    }

    @Test("SymlinkMounter Detach, ReplaceConflict, and OperationCoordinator serialization work end-to-end")
    func symlinkMounterDetachConflictAndCoordinator() async throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let paths = SkillXPaths(homeDirectory: home)
        try paths.ensureDirectories()
        let targets = makeTargets()
        let claudeRoot = home.appendingPathComponent(".claude/skills", isDirectory: true)
        let codexRoot = home.appendingPathComponent(".codex/skills", isDirectory: true)

        let skillName = try SkillName("sync-demo")
        let libDir = paths.libraryDirectory.appendingPathComponent("sync-demo", isDirectory: true)
        try writeText("---\nname: sync-demo\ndescription: Library version\n---\nLib", to: libDir.appendingPathComponent("SKILL.md"))

        // Loose local copy in claudeRoot -> mount returns conflict -> planReplaceConflict + executeReplaceConflict resolves it!
        let looseDir = claudeRoot.appendingPathComponent("sync-demo", isDirectory: true)
        try writeText("---\nname: sync-demo\ndescription: Loose copy\n---\nLocal", to: looseDir.appendingPathComponent("SKILL.md"))

        let watcher = FSEventsWatcher(debounceInterval: 0.15)
        let coordinator = OperationCoordinator(paths: paths, watcher: watcher)
        await coordinator.attachWatcher(watcher)

        try await coordinator.performMutation { p, _ in
            let mounter = SymlinkMounter(paths: p)
            let conflictOutcome = try mounter.mount(skillName: skillName, target: targets[0], allTargets: targets)
            if case .conflictWithLocalCopy = conflictOutcome {
                let replacePlan = try mounter.planReplaceConflict(skillName: skillName, target: targets[0], allTargets: targets)
                try mounter.executeReplaceConflict(replacePlan, allTargets: targets)
            } else {
                Issue.record("Expected conflictWithLocalCopy, got \(conflictOutcome)")
            }

            // Also mount in codexRoot cleanly
            let codexMount = try mounter.mount(skillName: skillName, target: targets[2], allTargets: targets)
            if case .mounted = codexMount { } else {
                Issue.record("Expected mounted in codex, got \(codexMount)")
            }

            // Now Detach both symlinks back into standalone local copies
            let detachPlan = try mounter.planDetach(skillName: skillName, allTargets: targets)
            #expect(detachPlan.preconditions.count == 2)
            try mounter.executeDetach(detachPlan, allTargets: targets)
        }

        // Both agent roots now hold real standalone directories (not symlinks) with library content
        #expect(!PreflightGuard.inspectPath(claudeRoot.appendingPathComponent("sync-demo")).isSymlink)
        #expect(!PreflightGuard.inspectPath(codexRoot.appendingPathComponent("sync-demo")).isSymlink)
        let detachedText = try String(contentsOf: codexRoot.appendingPathComponent("sync-demo/SKILL.md"), encoding: .utf8)
        #expect(detachedText.contains("Library version"))
    }
}
