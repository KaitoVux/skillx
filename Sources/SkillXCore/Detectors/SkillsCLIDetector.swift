import Foundation

/// Detects Vercel `npx skills` CLI managed entries from `~/.agents/.skill-lock.json`.
/// Fails CLOSED when the lockfile exists but is malformed (Red-Team F2).
public struct SkillsCLIDetector: OwnershipDetector, Sendable {
    public let id = "skills-cli"
    public let lockfileErrors: [LockfileError]

    private let lockfilePath: URL
    private let skillsByName: [String: String]
    private let lockfileUnreadable: Bool

    private struct AgentsSkillLockFile: Decodable {
        struct Entry: Decodable {
            let source: String?
            let sourceUrl: String?
        }
        let version: Int?
        let skills: [String: Entry]?
    }

    public init(paths: SkillXPaths) {
        self.lockfilePath = paths.agentsSkillsLockFile
        let fm = FileManager.default
        var errors: [LockfileError] = []
        var map: [String: String] = [:]
        var unreadable = false

        if fm.fileExists(atPath: paths.agentsSkillsLockFile.path) {
            do {
                let data = try Data(contentsOf: paths.agentsSkillsLockFile)
                let decoded = try JSONDecoder().decode(AgentsSkillLockFile.self, from: data)
                for (name, entry) in decoded.skills ?? [:] {
                    map[name] = entry.source ?? entry.sourceUrl ?? "skills-cli"
                }
            } catch {
                unreadable = true
                errors.append(LockfileError(
                    path: paths.agentsSkillsLockFile,
                    message: "Failed to parse ~/.agents/.skill-lock.json: \(error.localizedDescription)"
                ))
            }
        }

        self.skillsByName = map
        self.lockfileErrors = errors
        self.lockfileUnreadable = unreadable
    }

    public func classify(_ context: OwnershipContext) -> DetectionResult {
        if let source = skillsByName[context.skillName.rawValue] {
            return .matched(.externalSkillsCLI(source: source))
        }
        if lockfileUnreadable {
            return .unreadableLockfile(lockfilePath, "~/.agents/.skill-lock.json is unreadable.")
        }
        return .unmatched
    }
}
