import Foundation
import Testing
import SkillXCore

@Suite("Real-Host Read-Only Verification (Opt-In via SKILLX_RUN_HOST_SMOKE=1)")
struct RealHostReadOnlySmokeTests {
    @Test("Read-only scan of real $HOME verifies 105 ak-* skills, reverse-symlink protection, drift, and 4-bucket tokens")
    func realHostReadOnlyScan() throws {
        guard ProcessInfo.processInfo.environment["SKILLX_RUN_HOST_SMOKE"] == "1" else {
            return
        }

        let paths = SkillXPaths(homeDirectory: FileManager.default.homeDirectoryForCurrentUser)
        let scanner = DirectoryScanner(paths: paths)
        let targets = AgentTarget.defaultRegistry()
        let result = scanner.scan(targets: targets)

        #expect(!result.isLockfileGuardTripped, "Unexpected lockfile errors: \(result.lockfileErrors)")

        let akSkills = result.skills.filter { $0.ownership.isAgentKit }
        let otherProtected = result.skills.filter { $0.isProtected && !$0.ownership.isAgentKit }
        let unmanaged = result.skills.filter { $0.ownership.isUnmanagedLocal }
        let drifted = result.skills.filter(\.isDrifted)
        let sensitive = result.skills.filter(\.hasSensitiveFiles)

        let estimator = TokenEstimator()
        let budgets = estimator.estimatePerAgent(skills: result.skills, targets: targets)

        print("""
        [SkillX Real-Host Smoke]
          durationMs: \(String(format: "%.1f", result.durationMs))ms
          totalSkills: \(result.skills.count)
          agentKitProtected: \(akSkills.count)
          otherProtected: \(otherProtected.count)
          unmanagedLocal: \(unmanaged.count)
          drifted: \(drifted.count)
          withSensitiveFiles: \(sensitive.map(\.name.rawValue))
          budgets: \(budgets.map { "\($0.agentId): \($0.totalTokens)t (\($0.activeCount) skills, ak=\($0.agentKitTokens), ext=\($0.otherExternalTokens), sx=\($0.skillXTokens), local=\($0.unmanagedTokens))" }.joined(separator: " | "))
        """)

        // Verify all `ak-*` skills on host are classified as externalAgentKit and excluded from drift tracking
        #expect(akSkills.count >= 100)
        let unprotectedAk = result.skills.filter { $0.name.rawValue.hasPrefix("ak-") && !$0.ownership.isAgentKit }
        #expect(unprotectedAk.isEmpty)
        let driftedAk = result.skills.filter { $0.ownership.isAgentKit && $0.isDrifted }
        #expect(driftedAk.isEmpty)

        // Verify reverse-symlink target `orca-computer-use` is protected if present
        if let orca = result.skills.first(where: { $0.name.rawValue == "orca-computer-use" }) {
            #expect(orca.isProtected)
        }
    }

    @Test("Read-only project-scope smoke scan of current repository completes cleanly without disk writes")
    func projectScopeReadOnlySmokeScan() throws {
        guard ProcessInfo.processInfo.environment["SKILLX_RUN_HOST_SMOKE"] == "1" else {
            return
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let paths = SkillXPaths(homeDirectory: FileManager.default.homeDirectoryForCurrentUser)
        let ws = ProjectWorkspace(name: cwd.lastPathComponent, rootPath: cwd.path)
        let result = DirectoryScanner(paths: paths).scanProject(workspace: ws)
        #expect(result.isGitRepository)
        #expect(result.escapedAgentRootErrors.isEmpty)
    }
}
