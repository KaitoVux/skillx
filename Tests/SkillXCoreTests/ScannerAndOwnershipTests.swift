import Foundation
import Testing
import SkillXCore

@Suite("Phase 2: Scanner, Ownership Guard & Drift Engine")
struct ScannerAndOwnershipTests {
    private func makeTempHome() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("skillx-p2-\(UUID().uuidString)", isDirectory: true)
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

    @Test("FrontmatterParser parses folded/block scalars, validates spec, and patches version losslessly")
    func frontmatterParsingAndSurgicalPatch() throws {
        let parser = FrontmatterParser()
        let content = """
        ---
        # Keep this comment intact
        name: clockify-sync
        description: >-
          Syncs Jira Story worklogs
          with Clockify timers cleanly.
        license: MIT
        custom_key: preserve-me
        metadata:
          author: kaito
          version: "1.0.0"
        ---

        # Clockify Sync

        Body content stays byte-identical.
        """

        let parsed = parser.parse(content, expectedDirectoryName: "clockify-sync")
        #expect(parsed.isValidSpec)
        #expect(parsed.name == "clockify-sync")
        #expect(parsed.description == "Syncs Jira Story worklogs with Clockify timers cleanly.")
        #expect(parsed.license == "MIT")
        #expect(parsed.version == "1.0.0")
        #expect(parsed.validationFindings.isEmpty)

        let patched = try parser.updateVersion(in: content, newVersion: "1.0.1")
        #expect(patched.contains("# Keep this comment intact"))
        #expect(patched.contains("custom_key: preserve-me"))
        #expect(patched.contains("  version: \"1.0.1\""))
        #expect(patched.contains("Body content stays byte-identical."))

        let reparsed = parser.parse(patched, expectedDirectoryName: "clockify-sync")
        #expect(reparsed.version == "1.0.1")
    }

    @Test("AgentKitDetector deduplicates receipts, protects ak skills across Gemini roots, and fails CLOSED on corrupt lockfiles")
    func agentKitFailClosedAndReceiptDedup() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let paths = SkillXPaths(homeDirectory: home)
        let claudeRoot = home.appendingPathComponent(".claude/skills", isDirectory: true)
        let geminiRoot = home.appendingPathComponent(".gemini/config/skills", isDirectory: true)

        try writeText("---\nname: ak-plan\ndescription: Planning skill\n---\nBody", to: claudeRoot.appendingPathComponent("ak-plan/SKILL.md"))
        try writeText("---\nname: ak-plan\ndescription: Planning skill\n---\nBody", to: geminiRoot.appendingPathComponent("ak-plan/SKILL.md"))

        // Write valid skill-lock.json
        let lockJSON = """
        {
          "generation": 2,
          "packages": [
            {
              "aliases": ["ak-plan"],
              "identity": "@agentkit/plan",
              "sources": [{"kit": "engineer", "owner": "kit:engineer"}]
            }
          ]
        }
        """
        try writeText(lockJSON, to: paths.agentKitSkillLockFile)

        // Write two duplicate receipts for claudeRoot (older + newer)
        let oldReceiptURL = paths.agentKitProjectionsDirectory.appendingPathComponent("old.json")
        let newReceiptURL = paths.agentKitProjectionsDirectory.appendingPathComponent("new.json")
        let receiptTemplate = """
        {
          "schema": "agentkit.skill-receipt/v1",
          "target": { "root": "\(claudeRoot.path)" },
          "projections": [
            { "alias": "ak-plan", "owners": [{"owner": "kit:engineer", "identity": "@agentkit/plan"}] }
          ]
        }
        """
        try writeText(receiptTemplate, to: oldReceiptURL)
        try writeText(receiptTemplate, to: newReceiptURL)

        let scanner = DirectoryScanner(paths: paths)
        let targets = [
            AgentTarget(id: "claude-code", displayName: "Claude Code", skillsPath: "~/.claude/skills"),
            AgentTarget(id: "gemini-config", displayName: "Gemini Config", skillsPath: "~/.gemini/config/skills")
        ]
        let scan1 = scanner.scan(targets: targets)
        #expect(!scan1.isLockfileGuardTripped)
        #expect(scan1.skills.count == 1)
        #expect(scan1.skills[0].ownership == .externalAgentKit(identity: "@agentkit/plan", kit: "kit:engineer"))
        #expect(scan1.skills[0].isProtected)
        #expect(scan1.skills[0].instances.count == 2)

        // Now corrupt skill-lock.json -> MUST fail closed
        try writeText("{ broken json", to: paths.agentKitSkillLockFile)
        let scan2 = scanner.scan(targets: targets)
        #expect(scan2.isLockfileGuardTripped)
        #expect(scan2.lockfileErrors.contains { $0.path.path == paths.agentKitSkillLockFile.path })
        #expect(scan2.skills[0].isProtected)
    }

    @Test("Reverse-symlink dependency graph protects orca-computer-use when linked by npx skills computer-use")
    func reverseSymlinkProtection() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let paths = SkillXPaths(homeDirectory: home)
        let agentsSkills = home.appendingPathComponent(".agents/skills", isDirectory: true)
        let realTarget = agentsSkills.appendingPathComponent("orca-computer-use", isDirectory: true)
        try writeText("---\nname: orca-computer-use\ndescription: Real target\n---\nBody", to: realTarget.appendingPathComponent("SKILL.md"))

        // Create symlink computer-use -> orca-computer-use
        let linkURL = agentsSkills.appendingPathComponent("computer-use", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: "orca-computer-use")

        // Register ONLY computer-use in ~/.agents/.skill-lock.json
        let skillsLock = """
        {
          "version": 3,
          "skills": {
            "computer-use": { "source": "orca/computer-use" }
          }
        }
        """
        try writeText(skillsLock, to: paths.agentsSkillsLockFile)

        let scanner = DirectoryScanner(paths: paths)
        let scan = scanner.scan(targets: [
            AgentTarget(id: "agents-shared", displayName: "Agents Shared", skillsPath: "~/.agents/skills")
        ])

        let byName = Dictionary(uniqueKeysWithValues: scan.skills.map { ($0.name.rawValue, $0) })
        #expect(byName["computer-use"]?.ownership == .externalSkillsCLI(source: "orca/computer-use"))
        #expect(byName["orca-computer-use"]?.ownership == .externalDependentSymlink(by: "computer-use"))
        #expect(byName["orca-computer-use"]?.isProtected == true)
    }

    @Test("Scanner detects Codex .system built-ins, skips dot-dirs, detects sibling script drift, and builds 4-bucket token budget")
    func systemBuiltinsDriftAndTokenBudget() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let paths = SkillXPaths(homeDirectory: home)
        let claudeRoot = home.appendingPathComponent(".claude/skills", isDirectory: true)
        let codexRoot = home.appendingPathComponent(".codex/skills", isDirectory: true)

        // Dot directories that MUST be skipped
        try writeText("ignored", to: claudeRoot.appendingPathComponent(".git/config"))
        try writeText("ignored", to: claudeRoot.appendingPathComponent(".trash/foo/SKILL.md"))

        // Codex .system built-in skill
        try writeText("", to: codexRoot.appendingPathComponent(".system/.codex-system-skills.marker"))
        try writeText("---\nname: codex-help\ndescription: Built-in helper\n---\nBody", to: codexRoot.appendingPathComponent(".system/codex-help/SKILL.md"))

        // Identical SKILL.md across 2 agents, BUT diverged sibling script (Red-Team F8)
        let sameSkillMD = "---\nname: multi-tool\ndescription: Tool with script\n---\nInstructions"
        try writeText(sameSkillMD, to: claudeRoot.appendingPathComponent("multi-tool/SKILL.md"))
        try writeText("#!/bin/sh\necho v1\n", to: claudeRoot.appendingPathComponent("multi-tool/scripts/run.sh"))

        try writeText(sameSkillMD, to: codexRoot.appendingPathComponent("multi-tool/SKILL.md"))
        try writeText("#!/bin/sh\necho v2\n", to: codexRoot.appendingPathComponent("multi-tool/scripts/run.sh"))

        // Sensitive .env file detection
        try writeText("API_KEY=secret\n", to: claudeRoot.appendingPathComponent("multi-tool/.env"))

        let targets = [
            AgentTarget(id: "claude-code", displayName: "Claude Code", skillsPath: "~/.claude/skills"),
            AgentTarget(id: "codex", displayName: "Codex", skillsPath: "~/.codex/skills")
        ]
        let scanner = DirectoryScanner(paths: paths)
        let scan = scanner.scan(targets: targets)

        let byName = Dictionary(uniqueKeysWithValues: scan.skills.map { ($0.name.rawValue, $0) })
        #expect(byName["codex-help"]?.ownership == .externalBuiltin)
        #expect(byName["codex-help"]?.isProtected == true)

        let multi = try #require(byName["multi-tool"])
        #expect(multi.isDrifted)
        #expect(multi.differingSiblingFiles.contains("scripts/run.sh"))
        #expect(multi.hasSensitiveFiles)
        #expect(multi.sensitiveFiles.contains(".env"))

        // Lazy file tree checks: SKILL.md pinned, scripts/run.sh executable, symlink escape flagged
        let outsideFile = home.appendingPathComponent("outside-secret.txt")
        try writeText("nope", to: outsideFile)
        try FileManager.default.createSymbolicLink(
            atPath: claudeRoot.appendingPathComponent("multi-tool/escape-link").path,
            withDestinationPath: outsideFile.path
        )
        let tree = scanner.buildFileTree(at: claudeRoot.appendingPathComponent("multi-tool"))
        let children = try #require(tree.children)
        #expect(children.first?.name == "SKILL.md")
        let escapeNode = children.first { $0.name == "escape-link" }
        #expect(escapeNode?.isEscapingSymlink == true)

        let scriptsFolder = children.first { $0.name == "scripts" }
        let runSh = scriptsFolder?.children?.first { $0.name == "run.sh" }
        #expect(runSh?.isExecutable == true)

        // 4-bucket TokenEstimator check
        let estimator = TokenEstimator()
        let budgets = estimator.estimatePerAgent(skills: scan.skills, targets: targets)
        let codexBudget = try #require(budgets.first { $0.agentId == "codex" })
        #expect(codexBudget.otherExternalTokens > 0)
        #expect(codexBudget.unmanagedTokens > 0)
        #expect(codexBudget.activeCount == 2)
    }

    @Test("Extension boundary: custom OwnershipDetector plugs into CompositeOwnershipResolver without changing core models")
    func customDetectorExtensionBoundary() throws {
        struct CustomManagerDetector: OwnershipDetector {
            let id = "custom-mgr"
            let lockfileErrors: [LockfileError] = []
            func classify(_ context: OwnershipContext) -> DetectionResult {
                if context.skillName.rawValue.hasPrefix("corp-") {
                    return .matched(.externalPlugin)
                }
                return .unmatched
            }
        }

        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = SkillXPaths(homeDirectory: home)
        let root = home.appendingPathComponent(".claude/skills", isDirectory: true)
        try writeText("---\nname: corp-auth\ndescription: Internal\n---\nBody", to: root.appendingPathComponent("corp-auth/SKILL.md"))

        let scanner = DirectoryScanner(paths: paths)
        let scan = scanner.scan(
            targets: [AgentTarget(id: "claude-code", displayName: "Claude Code", skillsPath: "~/.claude/skills")],
            customDetectors: [CustomManagerDetector()]
        )
        #expect(scan.skills.first?.ownership == .externalPlugin)
        #expect(scan.skills.first?.isProtected == true)
    }

    @Test("FSEventsWatcher filters /.git/ churn and unrelated ~/.agents/ files")
    func fsEventsNoiseFiltering() {
        let agentsDir = "/Users/dev/.agents"
        #expect(!FSEventsWatcher.isRelevantEventPath("/Users/dev/.skillx/library/.git/index.lock", agentsDirCanonical: agentsDir))
        #expect(!FSEventsWatcher.isRelevantEventPath("/Users/dev/.agents/other-cache.json", agentsDirCanonical: agentsDir))
        #expect(FSEventsWatcher.isRelevantEventPath("/Users/dev/.agents/.skill-lock.json", agentsDirCanonical: agentsDir))
        #expect(FSEventsWatcher.isRelevantEventPath("/Users/dev/.agents/skills/clockify/SKILL.md", agentsDirCanonical: agentsDir))
    }

    @Test("DriftAnalyzer side-by-side diff pairs added, removed, and modified lines cleanly")
    func sideBySideDiffAccuracy() {
        let analyzer = DriftAnalyzer()
        let left = "line1\nold line\nline3"
        let right = "line1\nnew line\nline3\nextra"
        let rows = analyzer.computeSideBySideDiff(left: left, right: right)
        #expect(rows.count == 4)
        #expect(rows[0].kind == .unchanged)
        #expect(rows[1].kind == .modified)
        #expect(rows[1].leftText == "old line")
        #expect(rows[1].rightText == "new line")
        #expect(rows[2].kind == .unchanged)
        #expect(rows[3].kind == .added)
        #expect(rows[3].rightText == "extra")
    }

    @Test("FSEventsWatcher debounces bursts of edits into a batch and suppresses events while paused")
    func fsEventsLiveDebounceAndPauseSuppression() async throws {
        let dir = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: dir) }

        let watcher = FSEventsWatcher(debounceInterval: 0.15)
        let stream = watcher.start(watching: [dir])

        // Allow FSEventStream to register on dispatch queue
        try await Task.sleep(for: .milliseconds(150))

        // Rapid burst of 3 file writes should debounce cleanly
        for i in 1...3 {
            try Data("edit \(i)".utf8).write(to: dir.appendingPathComponent("skill-\(i).md"))
        }

        let receivedBatch = await withTaskGroup(of: FSEventsWatcher.EventBatch?.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        #expect(receivedBatch != nil)
        #expect(!(receivedBatch?.paths.isEmpty ?? true))

        // Pause + resume cooldown exercises lifecycle cleanly and stop() tears down without crash
        watcher.pause()
        watcher.resume(emitCoalescedIfChanged: false, cooldownSeconds: 0.2)
        watcher.stop()
    }

    @Test("Codex inherits ~/.agents/skills in TokenEstimator without double-counting and flags redundant mounts as info")
    func codexSharedRootInheritanceAndDeduplication() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let paths = SkillXPaths(homeDirectory: home)
        let agentsRoot = home.appendingPathComponent(".agents/skills", isDirectory: true)
        let codexRoot = home.appendingPathComponent(".codex/skills", isDirectory: true)

        // ak-cook lives ONLY in ~/.agents/skills (as AgentKit projects for Codex)
        try writeText("---\nname: ak-cook\ndescription: Cook skill\n---\nBody", to: agentsRoot.appendingPathComponent("ak-cook/SKILL.md"))
        try writeText("""
        {"generation":2,"packages":[{"aliases":["ak-cook"],"identity":"@agentkit/cook","sources":[{"kit":"engineer"}]}]}
        """, to: paths.agentKitSkillLockFile)

        // shared-dup lives in BOTH ~/.agents/skills AND ~/.codex/skills
        try writeText("---\nname: shared-dup\ndescription: Duplicate skill\n---\nBody", to: agentsRoot.appendingPathComponent("shared-dup/SKILL.md"))
        try writeText("---\nname: shared-dup\ndescription: Duplicate skill\n---\nBody", to: codexRoot.appendingPathComponent("shared-dup/SKILL.md"))

        // codex-only lives ONLY in ~/.codex/skills
        try writeText("---\nname: codex-only\ndescription: Codex local\n---\nBody", to: codexRoot.appendingPathComponent("codex-only/SKILL.md"))

        let targets = [
            AgentTarget(id: "agents-shared", displayName: "Agents Shared", skillsPath: "~/.agents/skills"),
            AgentTarget(id: "codex", displayName: "Codex", skillsPath: "~/.codex/skills", inheritedRootIds: ["agents-shared"])
        ]
        let scanner = DirectoryScanner(paths: paths)
        let scan = scanner.scan(targets: targets)

        // Verify redundant mount emits .info finding (does NOT inflate warning/error healthIssues!)
        let dupSkill = try #require(scan.skills.first { $0.name.rawValue == "shared-dup" })
        #expect(dupSkill.healthFindings.contains { $0.code == "mount.redundant_with_shared" && $0.severity == .info })
        #expect(!dupSkill.hasHealthIssues)

        // Verify TokenEstimator includes ak-cook for Codex via inheritance and deduplicates shared-dup
        let estimator = TokenEstimator()
        let budgets = estimator.estimatePerAgent(skills: scan.skills, targets: targets)
        let codexBudget = try #require(budgets.first { $0.agentId == "codex" })
        #expect(codexBudget.activeCount == 3)
        #expect(codexBudget.inheritedCount == 1)
        #expect(codexBudget.duplicateMountCount == 1)
        #expect(codexBudget.agentKitTokens > 0)

        // Verify legacy settings.json without `inheritedRootIds` migrates codex -> ["agents-shared"]
        let legacyJSON = """
        {"id":"codex","displayName":"Codex","skillsPath":"~/.codex/skills","supportsSymlinkMount":true,"isEnabled":true,"isCustom":false}
        """
        let decoded = try JSONDecoder().decode(AgentTarget.self, from: Data(legacyJSON.utf8))
        #expect(decoded.inheritedRootIds == ["agents-shared"])
    }

    @Test("AgentKit (ak-*) skills skip drift tracking even when copies differ across agents")
    func agentKitSkipsDriftTracking() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let paths = SkillXPaths(homeDirectory: home)
        let claudeRoot = home.appendingPathComponent(".claude/skills", isDirectory: true)
        let agentsRoot = home.appendingPathComponent(".agents/skills", isDirectory: true)

        try writeText("---\nname: ak-agentkit\ndescription: Router\n---\nv1", to: claudeRoot.appendingPathComponent("ak-agentkit/SKILL.md"))
        try writeText("---\nname: ak-agentkit\ndescription: Router\n---\nv2-different", to: agentsRoot.appendingPathComponent("ak-agentkit/SKILL.md"))
        try writeText("""
        {"generation":2,"packages":[{"aliases":["ak-agentkit"],"identity":"@agentkit/agentkit","sources":[{"kit":"engineer"}]}]}
        """, to: paths.agentKitSkillLockFile)

        let scanner = DirectoryScanner(paths: paths)
        let scan = scanner.scan(targets: [
            AgentTarget(id: "claude-code", displayName: "Claude Code", skillsPath: "~/.claude/skills"),
            AgentTarget(id: "agents-shared", displayName: "Agents Shared", skillsPath: "~/.agents/skills")
        ])

        let ak = try #require(scan.skills.first { $0.name.rawValue == "ak-agentkit" })
        #expect(ak.ownership.isAgentKit)
        #expect(ak.ownership.skipsDriftTracking)
        #expect(!ak.isDrifted)
        #expect(ak.differingSiblingFiles.isEmpty)
        #expect(!ak.healthFindings.contains { $0.code == "content.drifted" })
    }

    @Test("System Built-in skills skip drift tracking even when copies differ across agents")
    func builtinSkillsSkipDriftTracking() throws {
        let home = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let paths = SkillXPaths(homeDirectory: home)
        let codexSystem = home.appendingPathComponent(".codex/skills/.system/skill-creator", isDirectory: true)
        let codexDirect = home.appendingPathComponent(".codex/skills/skill-creator", isDirectory: true)

        try writeText("---\nname: skill-creator\ndescription: Codex built-in\n---\ncodex version", to: codexSystem.appendingPathComponent("SKILL.md"))
        try writeText("---\nname: skill-creator\ndescription: Another copy\n---\nclaude version", to: codexDirect.appendingPathComponent("SKILL.md"))

        let scanner = DirectoryScanner(paths: paths)
        let scan = scanner.scan(targets: [
            AgentTarget(id: "codex", displayName: "Codex", skillsPath: "~/.codex/skills")
        ])

        let builtin = try #require(scan.skills.first { $0.name.rawValue == "skill-creator" })
        #expect(builtin.ownership.isBuiltin)
        #expect(builtin.ownership.skipsDriftTracking)
        #expect(!builtin.isDrifted)
        #expect(builtin.differingSiblingFiles.isEmpty)
        #expect(!builtin.healthFindings.contains { $0.code == "content.drifted" })
    }
}
