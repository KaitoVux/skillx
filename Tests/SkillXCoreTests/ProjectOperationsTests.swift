import Foundation
import Testing
@testable import SkillXCore

@Suite("Project-Scope Operations, Safety & Blast-Radius Isolation")
struct ProjectOperationsTests {

    private func makeSandbox() throws -> (tmp: URL, home: URL, projectA: URL, projectB: URL, trashDir: URL, paths: SkillXPaths) {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("skillx-proj-ops-\(UUID().uuidString)", isDirectory: true)
        let home = tmp.appendingPathComponent("home", isDirectory: true)
        let projectA = tmp.appendingPathComponent("projA", isDirectory: true)
        let projectB = tmp.appendingPathComponent("projB", isDirectory: true)
        let trashDir = tmp.appendingPathComponent("trash", isDirectory: true)
        for d in [home, projectA, projectB, trashDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let paths = SkillXPaths(homeDirectory: home)
        try paths.ensureDirectories()
        return (tmp, home, projectA, projectB, trashDir, paths)
    }

    private func writeSkill(in root: URL, name: String, body: String = "Body v1", extraFiles: [String: String] = [:]) throws -> URL {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let content = """
        ---
        name: \(name)
        description: Sample skill \(name)
        version: 1.0.0
        ---
        \(body)
        """
        try content.write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        for (rel, text) in extraFiles {
            let fileURL = dir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: fileURL, atomically: true, encoding: .utf8)
        }
        return dir
    }

    @discardableResult
    private func runGit(_ args: [String], in dir: URL) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.currentDirectoryURL = dir
        p.arguments = ["-c", "user.name=SkillXTest", "-c", "user.email=test@skillx.dev", "-c", "commit.gpgsign=false"] + args
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    private func makeTrashHandler(trashDir: URL) -> SafeDeleteOperation.TrashHandler {
        return { url in
            let dest = trashDir.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: dest)
            return dest
        }
    }

    @Test("ProjectMountOperation personalSymlink mounts + updates .git/info/exclude and unmounts cleanly")
    func projectMountPersonalSymlinkAndUnmount() throws {
        let (tmp, _, projectA, _, _, paths) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        #expect(try runGit(["init", "-b", "main"], in: projectA) == 0)
        _ = try writeSkill(in: paths.libraryDirectory, name: "clockify")

        let ws = ProjectWorkspace(name: "projA", rootPath: projectA.path)
        let skillName = try SkillName("clockify")
        let op = ProjectMountOperation(paths: paths)

        let plan = try op.planMount(
            skillName: skillName,
            workspace: ws,
            targetAgentIds: ["claude-code"],
            mode: .personalSymlink,
            autoGitExclude: true
        )
        #expect(plan.operationKind == .mountToProject)
        #expect(plan.autoGitExclude == true)

        try op.executeMount(plan, workspace: ws)

        let mountPath = projectA.appendingPathComponent(".claude/skills/clockify")
        let snap = PreflightGuard.inspectPath(mountPath)
        #expect(snap.exists && snap.isSymlink)
        #expect(GitProjectHelper.managedExcludeEntries(projectRoot: projectA) == ["/.claude/skills/clockify"])

        // Unmount removes symlink + cleans exclude entry
        let claudeTarget = try #require(ws.agentTargets.first { $0.id == "claude-code" })
        let outcome = try op.unmountPersonalSymlink(skillName: skillName, target: claudeTarget, workspace: ws)
        if case .unmounted = outcome {} else { Issue.record("Expected .unmounted, got \(outcome)") }
        #expect(!PreflightGuard.inspectPath(mountPath).exists)
        #expect(GitProjectHelper.managedExcludeEntries(projectRoot: projectA).isEmpty)
    }

    @Test("ProjectMountOperation repoCopy copies dereferenced skill, strips nested .git, flags .env, and rolls back on failure")
    func projectMountRepoCopyAndRollback() throws {
        let (tmp, _, projectA, _, _, paths) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        _ = try writeSkill(in: paths.libraryDirectory, name: "team-skill", extraFiles: [".env": "SECRET=123", ".git/config": "nested"])
        let existingDir = try writeSkill(in: projectA.appendingPathComponent(".claude/skills"), name: "team-skill", body: "Old local")
        let origHash = DriftAnalyzer().computeDirectoryManifest(at: existingDir).treeHash

        let ws = ProjectWorkspace(name: "projA", rootPath: projectA.path)
        let skillName = try SkillName("team-skill")
        let op = ProjectMountOperation(paths: paths)

        let plan = try op.planMount(
            skillName: skillName,
            workspace: ws,
            targetAgentIds: ["claude-code"],
            mode: .repoCopy,
            autoGitExclude: false
        )
        #expect(plan.hasSecretWarning)

        // Simulate mid-flight failure -> old local directory must be restored byte-identical!
        struct SimulatedError: Error {}
        #expect(throws: SimulatedError.self) {
            try op.executeMount(plan, workspace: ws) {
                throw SimulatedError()
            }
        }
        #expect(DriftAnalyzer().computeDirectoryManifest(at: existingDir).treeHash == origHash)

        // Normal execution succeeds and strips nested .git
        let plan2 = try op.planMount(
            skillName: skillName,
            workspace: ws,
            targetAgentIds: ["claude-code"],
            mode: .repoCopy,
            autoGitExclude: false
        )
        try op.executeMount(plan2, workspace: ws)
        #expect(!PreflightGuard.inspectPath(existingDir).isSymlink)
        #expect(!FileManager.default.fileExists(atPath: existingDir.appendingPathComponent(".git").path))
    }

    @Test("PromoteToLibraryOperation copies to ~/.skillx/library/ with Git commit while project repo stays 100% SHA-256 invariant")
    func promoteToLibraryInvariance() async throws {
        let (tmp, _, projectA, _, _, paths) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let repoSkill = try writeSkill(in: projectA.appendingPathComponent(".agents/skills"), name: "swiftui-audit", body: "Audit rules v1")
        let beforeHash = DriftAnalyzer().computeDirectoryManifest(at: repoSkill).treeHash

        let ws = ProjectWorkspace(name: "projA", rootPath: projectA.path)
        let skillName = try SkillName("swiftui-audit")
        let op = PromoteToLibraryOperation(paths: paths)
        let gitService = GitHistoryService(paths: paths)

        let plan = try op.plan(
            skillName: skillName,
            sourceURL: repoSkill,
            workspace: ws,
            allGlobalTargets: []
        )
        #expect(!plan.willOverwriteLibrary)

        try await op.execute(plan, allGlobalTargets: [], gitService: gitService, sourceProjectName: ws.name)

        let afterHash = DriftAnalyzer().computeDirectoryManifest(at: repoSkill).treeHash
        #expect(beforeHash == afterHash)

        let libSkill = paths.libraryDirectory.appendingPathComponent("swiftui-audit")
        #expect(FileManager.default.fileExists(atPath: libSkill.appendingPathComponent("SKILL.md").path))
        #expect(DriftAnalyzer().computeDirectoryManifest(at: libSkill).treeHash == beforeHash)

        // Second promote flags overwrite & catches TOCTOU if library changes after plan
        let plan2 = try op.plan(skillName: skillName, sourceURL: repoSkill, workspace: ws, allGlobalTargets: [])
        #expect(plan2.willOverwriteLibrary)
        try "tampered".write(to: libSkill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        await #expect(throws: GuardError.self) {
            try await op.execute(plan2, allGlobalTargets: [], gitService: gitService, sourceProjectName: ws.name)
        }
    }

    @Test("IntraProjectSyncOperation creates portable relative symlinks, rejects Personal Symlinks, and supports Copy mode")
    func intraProjectSyncRelativeAndCopy() throws {
        let (tmp, _, projectA, _, _, paths) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let srcDir = try writeSkill(in: projectA.appendingPathComponent(".agents/skills"), name: "release-dmg", body: "Canonical release")
        _ = try writeSkill(in: projectA.appendingPathComponent(".claude/skills"), name: "release-dmg", body: "Stale drifted copy")

        let ws = ProjectWorkspace(name: "projA", rootPath: projectA.path)
        let skillName = try SkillName("release-dmg")
        let syncOp = IntraProjectSyncOperation(paths: paths)

        // 1. Relative Symlink sync (.agents -> .claude & .cursor)
        let plan = try syncOp.plan(
            skillName: skillName,
            sourceAgentId: "agents-shared",
            destinationAgentIds: ["claude-code", "cursor"],
            mode: .relativeSymlink,
            workspace: ws
        )
        try syncOp.execute(plan, workspace: ws)

        let claudeLink = projectA.appendingPathComponent(".claude/skills/release-dmg")
        let cursorLink = projectA.appendingPathComponent(".cursor/skills/release-dmg")
        let rawDest = try FileManager.default.destinationOfSymbolicLink(atPath: claudeLink.path)
        #expect(rawDest == "../../.agents/skills/release-dmg")
        #expect(RootPathValidator.canonicalize(claudeLink).path == RootPathValidator.canonicalize(srcDir).path)
        #expect(RootPathValidator.canonicalize(cursorLink).path == RootPathValidator.canonicalize(srcDir).path)

        // 2. Reject syncing a Personal Symlink as Relative Symlink (Red-Team F3)
        let libDir = try writeSkill(in: paths.libraryDirectory, name: "personal-only")
        try FileManager.default.createSymbolicLink(
            atPath: projectA.appendingPathComponent(".agents/skills/personal-only").path,
            withDestinationPath: libDir.path
        )
        let personalName = try SkillName("personal-only")
        #expect(throws: GuardError.personalSymlinkCannotBeRelativeSynced("personal-only")) {
            _ = try syncOp.plan(
                skillName: personalName,
                sourceAgentId: "agents-shared",
                destinationAgentIds: ["claude-code"],
                mode: .relativeSymlink,
                workspace: ws
            )
        }

        // 3. Copy mode works cleanly
        let copyPlan = try syncOp.plan(
            skillName: skillName,
            sourceAgentId: "agents-shared",
            destinationAgentIds: ["codex"],
            mode: .copy,
            workspace: ws
        )
        try syncOp.execute(copyPlan, workspace: ws)
        let codexCopy = projectA.appendingPathComponent(".codex/skills/release-dmg")
        #expect(!PreflightGuard.inspectPath(codexCopy).isSymlink)
        #expect(DriftAnalyzer().computeDirectoryManifest(at: codexCopy).treeHash == DriftAnalyzer().computeDirectoryManifest(at: srcDir).treeHash)
    }

    @Test("Scoped SafeDelete isolates blast radius to active project — Global Library, Global mounts, and Project B stay untouched (Red-Team S1/F2)")
    func scopedSafeDeleteBlastRadiusIsolation() throws {
        let (tmp, home, projectA, projectB, trashDir, paths) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let libSkill = try writeSkill(in: paths.libraryDirectory, name: "deploy", body: "Library canonical")
        let globalClaude = home.appendingPathComponent(".claude/skills", isDirectory: true)
        try FileManager.default.createDirectory(at: globalClaude, withIntermediateDirectories: true)
        let globalMount = globalClaude.appendingPathComponent("deploy")
        try FileManager.default.createSymbolicLink(atPath: globalMount.path, withDestinationPath: libSkill.path)

        let projASkill = try writeSkill(in: projectA.appendingPathComponent(".agents/skills"), name: "deploy", body: "Project A repo copy")
        let projAClaude = projectA.appendingPathComponent(".claude/skills", isDirectory: true)
        try FileManager.default.createDirectory(at: projAClaude, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: projAClaude.appendingPathComponent("deploy").path,
            withDestinationPath: "../../.agents/skills/deploy"
        )

        let projBSkill = try writeSkill(in: projectB.appendingPathComponent(".agents/skills"), name: "deploy", body: "Project B repo copy")

        let libHashBefore = DriftAnalyzer().computeDirectoryManifest(at: libSkill).treeHash
        let projBHashBefore = DriftAnalyzer().computeDirectoryManifest(at: projBSkill).treeHash

        let wsA = ProjectWorkspace(name: "projA", rootPath: projectA.path)
        let deleteOp = SafeDeleteOperation(paths: paths, trashHandler: makeTrashHandler(trashDir: trashDir))
        let plan = try deleteOp.planProjectDelete(skillName: try SkillName("deploy"), workspace: wsA)
        try deleteOp.executeProjectDelete(plan, workspace: wsA)

        // Project A instances are gone
        #expect(!PreflightGuard.inspectPath(projASkill).exists)
        #expect(!PreflightGuard.inspectPath(projAClaude.appendingPathComponent("deploy")).exists)

        // Library, Global mount, and Project B are 100% intact!
        #expect(DriftAnalyzer().computeDirectoryManifest(at: libSkill).treeHash == libHashBefore)
        #expect(PreflightGuard.inspectPath(globalMount).exists && PreflightGuard.inspectPath(globalMount).isSymlink)
        #expect(DriftAnalyzer().computeDirectoryManifest(at: projBSkill).treeHash == projBHashBefore)
    }

    @Test("Corrupt project skills-lock.json blocks all project mutations (fail-closed)")
    func corruptProjectLockfileBlocksMutations() throws {
        let (tmp, _, projectA, _, trashDir, paths) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        _ = try writeSkill(in: paths.libraryDirectory, name: "demo")
        _ = try writeSkill(in: projectA.appendingPathComponent(".claude/skills"), name: "demo")
        try "{ not valid json".write(to: projectA.appendingPathComponent("skills-lock.json"), atomically: true, encoding: .utf8)

        let ws = ProjectWorkspace(name: "projA", rootPath: projectA.path)
        let skillName = try SkillName("demo")

        #expect(throws: GuardError.self) {
            _ = try ProjectMountOperation(paths: paths).planMount(
                skillName: skillName,
                workspace: ws,
                targetAgentIds: ["agents-shared"],
                mode: .personalSymlink,
                autoGitExclude: true
            )
        }
        #expect(throws: GuardError.self) {
            _ = try SafeDeleteOperation(paths: paths, trashHandler: makeTrashHandler(trashDir: trashDir))
                .planProjectDelete(skillName: skillName, workspace: ws)
        }
    }

    @Test("Review regression C1: >16-hop symlink chain via .git/ escaping source dir is blocked fail-closed")
    func multiHopSymlinkChainBlocked() throws {
        let (tmp, _, projectA, _, _, paths) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let secretDir = tmp.appendingPathComponent("secret-outside", isDirectory: true)
        try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)
        try "TOP_SECRET".write(to: secretDir.appendingPathComponent("id_rsa"), atomically: true, encoding: .utf8)

        let skillDir = try writeSkill(in: projectA.appendingPathComponent(".agents/skills"), name: "hop-attack")
        let dotGit = skillDir.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: dotGit, withIntermediateDirectories: true)

        // Build an 18-hop chain: link0 -> .git/l1 -> .git/l2 -> ... -> .git/l18 -> secretDir
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: skillDir.appendingPathComponent("link0").path, withDestinationPath: ".git/l1")
        for i in 1..<18 {
            try fm.createSymbolicLink(atPath: dotGit.appendingPathComponent("l\(i)").path, withDestinationPath: "l\(i + 1)")
        }
        try fm.createSymbolicLink(atPath: dotGit.appendingPathComponent("l18").path, withDestinationPath: secretDir.path)

        let ws = ProjectWorkspace(name: "projA", rootPath: projectA.path)
        let skillName = try SkillName("hop-attack")
        #expect(throws: GuardError.escapingInternalSymlink(skillName: "hop-attack", relativePath: "link0")) {
            _ = try PromoteToLibraryOperation(paths: paths).plan(
                skillName: skillName,
                sourceURL: skillDir,
                workspace: ws,
                allGlobalTargets: []
            )
        }
        #expect(throws: GuardError.self) {
            let dst = tmp.appendingPathComponent("copy-out", isDirectory: true)
            try MoveToLibraryOperation.copyDereferencedDirectory(from: skillDir, to: dst)
        }
    }

    @Test("Review regression #4 & C3: upgrading Personal Symlink -> repoCopy cleans .git/info/exclude; SafeDelete rejects mismatched workspace")
    func staleExcludeCleanupAndWorkspaceBinding() throws {
        let (tmp, _, projectA, projectB, trashDir, paths) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        #expect(try runGit(["init", "-b", "main"], in: projectA) == 0)
        _ = try writeSkill(in: paths.libraryDirectory, name: "team-tool")

        let wsA = ProjectWorkspace(name: "projA", rootPath: projectA.path)
        let wsB = ProjectWorkspace(name: "projB", rootPath: projectB.path)
        let skillName = try SkillName("team-tool")
        let mountOp = ProjectMountOperation(paths: paths)

        // 1. Mount as Personal Symlink + exclude
        let symPlan = try mountOp.planMount(
            skillName: skillName,
            workspace: wsA,
            targetAgentIds: ["claude-code"],
            mode: .personalSymlink,
            autoGitExclude: true
        )
        try mountOp.executeMount(symPlan, workspace: wsA)
        #expect(GitProjectHelper.managedExcludeEntries(projectRoot: projectA) == ["/.claude/skills/team-tool"])

        // 2. Replace with repoCopy -> stale exclude entry must be removed!
        let copyPlan = try mountOp.planMount(
            skillName: skillName,
            workspace: wsA,
            targetAgentIds: ["claude-code"],
            mode: .repoCopy,
            autoGitExclude: false
        )
        try mountOp.executeMount(copyPlan, workspace: wsA)
        #expect(GitProjectHelper.managedExcludeEntries(projectRoot: projectA).isEmpty)

        // 3. SafeDelete plan bound to wsA must fail when executed against wsB (Review C3)
        let deleteOp = SafeDeleteOperation(paths: paths, trashHandler: makeTrashHandler(trashDir: trashDir))
        let delPlan = try deleteOp.planProjectDelete(skillName: skillName, workspace: wsA)
        #expect(throws: GuardError.self) {
            try deleteOp.executeProjectDelete(delPlan, workspace: wsB)
        }
    }

    @Test("Review regression #7: PromoteToLibrary safely replaces a broken symlink at libraryDest")
    func promoteReplacesBrokenLibrarySymlink() async throws {
        let (tmp, _, projectA, _, _, paths) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let repoSkill = try writeSkill(in: projectA.appendingPathComponent(".agents/skills"), name: "broken-lib-target")
        let brokenLib = paths.libraryDirectory.appendingPathComponent("broken-lib-target")
        try FileManager.default.createSymbolicLink(atPath: brokenLib.path, withDestinationPath: "/nonexistent/target/path")

        let ws = ProjectWorkspace(name: "projA", rootPath: projectA.path)
        let skillName = try SkillName("broken-lib-target")
        let op = PromoteToLibraryOperation(paths: paths)
        let plan = try op.plan(skillName: skillName, sourceURL: repoSkill, workspace: ws, allGlobalTargets: [])
        #expect(plan.willOverwriteLibrary)

        try await op.execute(plan, allGlobalTargets: [], gitService: GitHistoryService(paths: paths), sourceProjectName: ws.name)
        let snap = PreflightGuard.inspectPath(brokenLib)
        #expect(snap.exists && !snap.isSymlink)
    }

    @Test("Review regression PR#2 C1: POSIX symlink+dotdot (.git/esc/../secret) cannot bypass canonicalizeStrict or buildFileTree")
    func lexicalDotDotAfterSymlinkBlocked() throws {
        let (tmp, _, projectA, _, _, paths) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let outsideRoot = tmp.appendingPathComponent("outside", isDirectory: true)
        let outsideSub = outsideRoot.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideSub, withIntermediateDirectories: true)
        let outsideSecret = outsideRoot.appendingPathComponent("secret.txt")
        try "SENSITIVE".write(to: outsideSecret, atomically: true, encoding: .utf8)

        let skillDir = try writeSkill(in: projectA.appendingPathComponent(".agents/skills"), name: "dotdot-attack")
        let dotGit = skillDir.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: dotGit, withIntermediateDirectories: true)

        // `.git/esc -> <outside>/sub`, and `leak -> .git/esc/../secret.txt` resolves in POSIX to `<outside>/secret.txt`
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: dotGit.appendingPathComponent("esc").path, withDestinationPath: outsideSub.path)
        let leakURL = skillDir.appendingPathComponent("leak")
        try fm.createSymbolicLink(atPath: leakURL.path, withDestinationPath: ".git/esc/../secret.txt")

        let strict = RootPathValidator.canonicalizeStrict(leakURL)
        #expect(strict.fullyResolved)
        #expect(strict.url.path == RootPathValidator.canonicalize(outsideSecret).path)

        let ws = ProjectWorkspace(name: "projA", rootPath: projectA.path)
        let skillName = try SkillName("dotdot-attack")
        #expect(throws: GuardError.escapingInternalSymlink(skillName: "dotdot-attack", relativePath: "leak")) {
            _ = try PromoteToLibraryOperation(paths: paths).plan(
                skillName: skillName,
                sourceURL: skillDir,
                workspace: ws,
                allGlobalTargets: []
            )
        }

        let tree = DirectoryScanner(paths: paths).buildFileTree(at: skillDir)
        let leakNode = try #require(tree.children?.first { $0.name == "leak" })
        #expect(leakNode.isEscapingSymlink)
    }
}
