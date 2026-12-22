import Foundation

/// Detects Vercel `npx skills` CLI project-scope managed entries from `<project>/skills-lock.json`.
/// Fails CLOSED for the project when `skills-lock.json` exists but is unreadable or malformed.
public struct ProjectSkillsCLIDetector: OwnershipDetector, Sendable {
    public let id = "project-skills-cli"
    public let lockfileErrors: [LockfileError]

    private let lockfilePath: URL
    private let skillsByName: [String: String]
    private let lockfileUnreadable: Bool

    private struct ProjectSkillsLockFile: Decodable {
        struct Entry: Decodable {
            let source: String?
            let sourceUrl: String?
            let computedHash: String?
        }
        let version: Int?
        let skills: [String: Entry]?
    }

    public init(projectRoot: URL) {
        let canonicalRoot = RootPathValidator.canonicalize(projectRoot)
        let lockURL = canonicalRoot.appendingPathComponent("skills-lock.json", isDirectory: false)
        self.lockfilePath = lockURL

        let fm = FileManager.default
        var errors: [LockfileError] = []
        var map: [String: String] = [:]
        var unreadable = false

        if fm.fileExists(atPath: lockURL.path) {
            do {
                let data = try Data(contentsOf: lockURL)
                let decoded = try JSONDecoder().decode(ProjectSkillsLockFile.self, from: data)
                for (name, entry) in decoded.skills ?? [:] {
                    map[name] = entry.source ?? entry.sourceUrl ?? "skills-lock.json"
                }
            } catch {
                unreadable = true
                errors.append(LockfileError(
                    path: lockURL,
                    message: "Failed to parse project skills-lock.json: \(error.localizedDescription)"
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
            return .unreadableLockfile(lockfilePath, "Project skills-lock.json is unreadable.")
        }
        return .unmatched
    }
}
