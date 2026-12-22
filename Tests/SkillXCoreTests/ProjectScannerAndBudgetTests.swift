import Foundation
import Testing
@testable import SkillXCore

@Suite("Project Scanner, Lockfile Detectors, Git Exclude & Effective Budget")
struct ProjectScannerAndBudgetTests {

    private func makeSandbox() throws -> (tmp: URL, home: URL, project: URL, paths: SkillXPaths) {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("skillx-proj-scan-\(UUID().uuidString)", isDirectory: true)
        let home = tmp.appendingPathComponent("home", isDirectory: true)
        let project = tmp.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let paths = SkillXPaths(homeDirectory: home)
        try paths.ensureDirectories()
        return (tmp, home, project, paths)
    }

    private func writeSkill(in root: URL, name: String, description: String = "Test skill description", body: String = "Instructions") throws -> URL {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let content = """
        ---
        name: \(name)
        description: \(description)
        version: 1.0.0
        ---
        \(body)
        """
        try content.write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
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

    @Test("ProjectSkillsCLIDetector detects skills-lock.json and fails closed on corrupt JSON without affecting Global")
    func projectSkillsLockfileFailClosed() throws {
        let (tmp, _, project, paths) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let claudeSkills = project.appendingPathComponent(".claude/skills", isDirectory: true)
        _ = try writeSkill(in: claudeSkills, name: "vercel-deploy")
        _ = try writeSkill(in: claudeSkills, name: "repo-custom")

        let validLock = """
        {
          "version": 2,
          "skills": {
            "vercel-deploy": {
              "source": "vercel-labs/skills",
              "computedHash": "abc123"
            }
          }
        }
        """
        let lockURL = project.appendingPathComponent("skills-lock.json")
        try validLock.write(to: lockURL, atomically: true, encoding: .utf8)

        let ws = ProjectWorkspace(name: "repo", rootPath: project.path)
        let scanner = DirectoryScanner(paths: paths)
        let result = scanner.scanProject(workspace: ws)
        #expect(!result.isLockfileGuardTripped)
        let vercel = try #require(result.projectSkills.first { $0.name.rawValue == "vercel-deploy" })
        let custom = try #require(result.projectSkills.first { $0.name.rawValue == "repo-custom" })
        #expect(vercel.ownership == .externalSkillsCLI(source: "vercel-labs/skills"))
        #expect(vercel.isProtected)
        #expect(custom.ownership == .unmanagedLocal)
        #expect(!custom.isProtected)

        // Corrupt skills-lock.json -> trips fail-closed ONLY for project, NOT global
        try "{ broken json".write(to: lockURL, atomically: true, encoding: .utf8)
        let corruptProjectResult = scanner.scanProject(workspace: ws)
        #expect(corruptProjectResult.isLockfileGuardTripped)

        let globalResult = scanner.scan(targets: [])
        #expect(!globalResult.isLockfileGuardTripped)
    }

    @Test("Symlinked project agent root escaping project is rejected during scan (Red-Team S1)")
    func symlinkedAgentRootBlocked() throws {
        let (tmp, home, project, paths) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let globalClaude = home.appendingPathComponent(".claude/skills", isDirectory: true)
        _ = try writeSkill(in: globalClaude, name: "global-secret-skill")

        let dotClaude = project.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: dotClaude, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: dotClaude.appendingPathComponent("skills").path,
            withDestinationPath: globalClaude.path
        )

        let ws = ProjectWorkspace(name: "repo", rootPath: project.path)
        let result = DirectoryScanner(paths: paths).scanProject(workspace: ws)
        #expect(result.projectSkills.isEmpty)
        #expect(!result.escapedAgentRootErrors.isEmpty)
    }

    @Test("Shadowed Repo Local skill is not corrupted by ~/.skillx/library/ copy (Red-Team F2)")
    func shadowedRepoSkillNotMergedWithLibrary() throws {
        let (tmp, _, project, paths) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        _ = try writeSkill(in: paths.libraryDirectory, name: "review", description: "Global lib review", body: "Global body")
        _ = try writeSkill(in: paths.libraryDirectory, name: "unmounted-lib", description: "Available lib skill")
        let repoSkill = try writeSkill(in: project.appendingPathComponent(".agents/skills"), name: "review", description: "Repo override review", body: "Repo body")

        let ws = ProjectWorkspace(name: "repo", rootPath: project.path)
        let result = DirectoryScanner(paths: paths).scanProject(workspace: ws, globalSkillNames: ["review"])

        let review = try #require(result.projectSkills.first { $0.name.rawValue == "review" })
        #expect(review.ownership == .unmanagedLocal)
        #expect(!review.isDrifted)
        #expect(review.shadowsGlobalSkill)
        #expect(review.libraryPath == nil)
        #expect(RootPathValidator.canonicalize(try #require(review.primarySourceURL)).path == RootPathValidator.canonicalize(repoSkill).path)

        #expect(result.availableLibrarySkills.count == 1)
        #expect(result.availableLibrarySkills[0].name.rawValue == "unmounted-lib")
        #expect(result.availableLibrarySkills[0].isAvailableFromLibraryOnly)
    }

    @Test("GitProjectHelper classifies tracked/untracked/excluded and manages worktree-safe info/exclude (Red-Team F1/S2)")
    func gitWorktreeAndExclude() throws {
        let (tmp, _, project, _) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        #expect(try runGit(["init", "-b", "main"], in: project) == 0)
        _ = try writeSkill(in: project.appendingPathComponent(".agents/skills"), name: "tracked-skill")
        #expect(try runGit(["add", "."], in: project) == 0)
        #expect(try runGit(["commit", "-m", "init"], in: project) == 0)

        // Create linked Git worktree
        let wt = tmp.appendingPathComponent("repo-wt", isDirectory: true)
        #expect(try runGit(["worktree", "add", "-b", "feat-wt", wt.path], in: project) == 0)

        let repoMain = try #require(GitProjectHelper.resolveRepository(for: project))
        let repoWT = try #require(GitProjectHelper.resolveRepository(for: wt))
        #expect(repoMain.currentBranch == "main")
        #expect(repoWT.currentBranch == "feat-wt")
        #expect(repoMain.gitCommonDir == repoWT.gitCommonDir)

        // Pre-seed user exclude line
        let excludeURL = repoMain.gitCommonDir.appendingPathComponent("info/exclude")
        try FileManager.default.createDirectory(at: excludeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "*.local-user-note\n".write(to: excludeURL, atomically: true, encoding: .utf8)

        // Add exclude in main and in worktree — separate namespaced marker blocks!
        try GitProjectHelper.syncExcludeEntry(projectRoot: project, projectRelativePath: ".claude/skills/personal-a", present: true)
        try GitProjectHelper.syncExcludeEntry(projectRoot: wt, projectRelativePath: ".claude/skills/personal-b", present: true)

        #expect(GitProjectHelper.managedExcludeEntries(projectRoot: project) == ["/.claude/skills/personal-a"])
        #expect(GitProjectHelper.managedExcludeEntries(projectRoot: wt) == ["/.claude/skills/personal-b"])

        // Removing main entry leaves worktree entry and user line intact
        try GitProjectHelper.syncExcludeEntry(projectRoot: project, projectRelativePath: ".claude/skills/personal-a", present: false)
        #expect(GitProjectHelper.managedExcludeEntries(projectRoot: project).isEmpty)
        #expect(GitProjectHelper.managedExcludeEntries(projectRoot: wt) == ["/.claude/skills/personal-b"])
        let content = try String(contentsOf: excludeURL, encoding: .utf8)
        #expect(content.contains("*.local-user-note"))

        // Verify Git states in worktree
        _ = try writeSkill(in: wt.appendingPathComponent(".claude/skills"), name: "personal-b")
        _ = try writeSkill(in: wt.appendingPathComponent(".claude/skills"), name: "untracked-c")
        let states = GitProjectHelper.inspectGitStates(
            projectRoot: wt,
            relativePaths: [".agents/skills/tracked-skill", ".claude/skills/personal-b", ".claude/skills/untracked-c"]
        )
        #expect(states[".agents/skills/tracked-skill"] == .tracked)
        #expect(states[".claude/skills/personal-b"] == .ignoredOrExcluded)
        #expect(states[".claude/skills/untracked-c"] == .untracked)
    }

    @Test("TokenEstimator.estimateEffectiveProjectTotal deduplicates per-agent shadowing and .agents inheritance (Red-Team A1)")
    func effectiveTotalBudgetMath() throws {
        let estimator = TokenEstimator()
        let sharedName = try SkillName("shared-override")
        let globalOnlyName = try SkillName("global-only")
        let projOnlyName = try SkillName("proj-only")

        func makeRecord(name: SkillName, tokens: Int, agentIds: [String], scopeKey: String, ownership: OwnershipTier = .skillXLibrary) -> SkillRecord {
            let instances = agentIds.map { aid in
                SkillInstance(
                    agentId: aid,
                    agentDisplayName: aid,
                    path: URL(fileURLWithPath: "/tmp/\(scopeKey)/\(aid)/\(name.rawValue)"),
                    resolvedPath: URL(fileURLWithPath: "/tmp/\(scopeKey)/\(aid)/\(name.rawValue)"),
                    mountState: .copy,
                    ownership: ownership,
                    skillMDHash: "h",
                    treeHash: "t",
                    modifiedAt: nil,
                    diskBytes: 10,
                    scopeKey: scopeKey
                )
            }
            return SkillRecord(
                name: name,
                displayName: name.rawValue,
                description: "",
                version: nil,
                ownership: ownership,
                libraryPath: nil,
                instances: instances,
                isDrifted: false,
                differingSiblingFiles: [],
                healthFindings: [],
                estimatedMetadataTokens: tokens,
                totalDiskBytes: 10,
                hasSensitiveFiles: false,
                sensitiveFiles: [],
                frontmatter: nil,
                scopeKey: scopeKey
            )
        }

        let globalSkills = [
            makeRecord(name: sharedName, tokens: 100, agentIds: ["claude-code", "agents-shared", "antigravity-cli", "gemini-config"], scopeKey: "global"),
            makeRecord(name: globalOnlyName, tokens: 50, agentIds: ["claude-code", "antigravity-cli"], scopeKey: "global")
        ]
        // Project puts `shared-override` ONLY in `.agents/skills` (shadows codex/opencode/gemini, NOT claude-code!)
        // and `proj-only` in `.claude/skills`.
        let projectSkills = [
            makeRecord(name: sharedName, tokens: 140, agentIds: ["agents-shared"], scopeKey: "project:1", ownership: .unmanagedLocal),
            makeRecord(name: projOnlyName, tokens: 60, agentIds: ["claude-code"], scopeKey: "project:1", ownership: .unmanagedLocal)
        ]

        let breakdowns = estimator.estimateEffectiveProjectTotal(
            globalSkills: globalSkills,
            projectSkills: projectSkills,
            globalTargets: AgentTarget.defaultRegistry(),
            projectTargets: ProjectAgentTarget.defaultProjectRegistry()
        )

        let claude = try #require(breakdowns.first { $0.agentId == "claude-code" })
        // Claude doesn't inherit .agents/skills -> keeps both global (100 + 50 = 150) + proj-only (60) = 210, 0 shadowed
        #expect(claude.globalTokens == 150)
        #expect(claude.projectTokens == 60)
        #expect(claude.shadowedGlobalCount == 0)
        #expect(claude.totalTokens == 210)

        let codex = try #require(breakdowns.first { $0.agentId == "codex" })
        // Codex inherits global agents-shared (100) AND project agents-shared (140) -> 1 shadowed, effective = 140
        #expect(codex.globalTokens == 0)
        #expect(codex.projectTokens == 140)
        #expect(codex.shadowedGlobalCount == 1)
        #expect(codex.totalTokens == 140)

        let gemini = try #require(breakdowns.first { $0.agentId == "gemini" })
        // Gemini maps to global [antigravity-cli, gemini-config] (deduped: shared=100, globalOnly=50)
        // Project inherits .agents/skills (shared=140) -> shadows shared, keeps globalOnly (50) -> total = 190
        #expect(gemini.globalTokens == 50)
        #expect(gemini.projectTokens == 140)
        #expect(gemini.shadowedGlobalCount == 1)
        #expect(gemini.totalTokens == 190)
    }

    @Test("FSEventsWatcher project filter drops unrelated repo source churn and accepts project skills + skills-lock.json")
    func projectWatchFilter() {
        let filter = FSEventsWatcher.ProjectWatchFilter(
            canonicalProjectRoot: "/Users/dev/my-app",
            allowedRelativePrefixes: [".claude/skills", ".agents/skills"]
        )
        #expect(!FSEventsWatcher.isRelevantEventPath("/Users/dev/my-app/Sources/App.swift", agentsDirCanonical: nil, projectFilter: filter))
        #expect(!FSEventsWatcher.isRelevantEventPath("/Users/dev/my-app/node_modules/pkg/index.js", agentsDirCanonical: nil, projectFilter: filter))
        #expect(!FSEventsWatcher.isRelevantEventPath("/Users/dev/my-app/.git/HEAD", agentsDirCanonical: nil, projectFilter: filter))
        #expect(FSEventsWatcher.isRelevantEventPath("/Users/dev/my-app/.claude/skills/foo/SKILL.md", agentsDirCanonical: nil, projectFilter: filter))
        #expect(FSEventsWatcher.isRelevantEventPath("/Users/dev/my-app/skills-lock.json", agentsDirCanonical: nil, projectFilter: filter))
        #expect(FSEventsWatcher.isRelevantEventPath("/Users/dev/my-app/.agentkit/state/skill-lock.json", agentsDirCanonical: nil, projectFilter: filter))
        #expect(FSEventsWatcher.isRelevantEventPath("/Users/dev/.skillx/library/foo/SKILL.md", agentsDirCanonical: nil, projectFilter: filter))
    }

    @Test("Review regression #5: GitProjectHelper rejects newline injection, symlinked exclude file, and avoids empty file creation on remove")
    func gitExcludeHardening() throws {
        let (tmp, _, project, _) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        #expect(try runGit(["init", "-b", "main"], in: project) == 0)
        let repo = try #require(GitProjectHelper.resolveRepository(for: project))
        let excludeURL = repo.gitCommonDir.appendingPathComponent("info/exclude")
        try? FileManager.default.removeItem(at: excludeURL)

        // Removing non-existent entry when exclude file doesn't exist must NOT create empty file
        try GitProjectHelper.syncExcludeEntry(projectRoot: project, projectRelativePath: ".claude/skills/nope", present: false)
        #expect(!FileManager.default.fileExists(atPath: excludeURL.path))

        // Newline injection and `..` traversal must be rejected
        #expect(throws: GitExcludeError.self) {
            try GitProjectHelper.syncExcludeEntry(projectRoot: project, projectRelativePath: ".claude/skills/ok\n!secrets/*", present: true)
        }
        #expect(throws: GitExcludeError.self) {
            try GitProjectHelper.syncExcludeEntry(projectRoot: project, projectRelativePath: "../escape", present: true)
        }

        // Symlinked info/exclude must be rejected
        let targetOutside = tmp.appendingPathComponent("victim.txt")
        try "untouched".write(to: targetOutside, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: excludeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: excludeURL.path, withDestinationPath: targetOutside.path)
        #expect(throws: GitExcludeError.self) {
            try GitProjectHelper.syncExcludeEntry(projectRoot: project, projectRelativePath: ".claude/skills/a", present: true)
        }
        #expect(try String(contentsOf: targetOutside, encoding: .utf8) == "untouched")
    }

    @Test("Project-scoped AgentKit state locks ak skills and fails closed on corrupt receipt without locking Global")
    func projectAgentKitStateFailClosed() throws {
        let (tmp, _, project, paths) = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: tmp) }

        let claudeSkills = project.appendingPathComponent(".claude/skills", isDirectory: true)
        _ = try writeSkill(in: claudeSkills, name: "ak-project-skill")
        let akState = project.appendingPathComponent(".agentkit/state", isDirectory: true)
        let akProjDir = akState.appendingPathComponent("skill-projections", isDirectory: true)
        try FileManager.default.createDirectory(at: akProjDir, withIntermediateDirectories: true)

        let lockJSON = """
        {
          "packages": [
            { "identity": "@agentkit/ak-project-skill", "aliases": ["ak-project-skill"], "sources": [{"kit": "engineer"}] }
          ]
        }
        """
        try lockJSON.write(to: akState.appendingPathComponent("skill-lock.json"), atomically: true, encoding: .utf8)

        let ws = ProjectWorkspace(name: "repo", rootPath: project.path)
        let scanner = DirectoryScanner(paths: paths)
        let okScan = scanner.scanProject(workspace: ws)
        #expect(!okScan.isLockfileGuardTripped)
        let ak = try #require(okScan.projectSkills.first { $0.name.rawValue == "ak-project-skill" })
        #expect(ak.ownership.isAgentKit && ak.isProtected)

        // Corrupt project projection receipt -> fails closed ONLY in project
        try "{ corrupt".write(to: akProjDir.appendingPathComponent("bad.json"), atomically: true, encoding: .utf8)
        #expect(scanner.scanProject(workspace: ws).isLockfileGuardTripped)
        #expect(!scanner.scan(targets: []).isLockfileGuardTripped)
    }
}
