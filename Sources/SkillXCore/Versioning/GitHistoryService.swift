import Foundation

// MARK: - Snapshot Models

public struct SkillSnapshot: Identifiable, Hashable, Sendable {
    public let id: String // Full 40-hex commit SHA
    public let shortHash: String
    public let version: String?
    public let message: String
    public let date: Date
    public let isCurrent: Bool

    public init(
        id: String,
        version: String?,
        message: String,
        date: Date,
        isCurrent: Bool
    ) {
        self.id = id
        self.shortHash = String(id.prefix(7))
        self.version = version
        self.message = message
        self.date = date
        self.isCurrent = isCurrent
    }
}

public struct SnapshotDiff: Sendable {
    public let fromCommit: String
    public let skillMDDiff: [SideBySideDiffRow]
    public let changedFiles: [String]

    public init(fromCommit: String, skillMDDiff: [SideBySideDiffRow], changedFiles: [String]) {
        self.fromCommit = fromCommit
        self.skillMDDiff = skillMDDiff
        self.changedFiles = changedFiles
    }
}

public enum GitHistoryError: Error, LocalizedError, Equatable, Sendable {
    case gitUnavailable
    case invalidCommitHash(String)
    case skillNotInLibrary(String)
    case gitCommandFailed(command: String, stderr: String, exitCode: Int32)

    public var errorDescription: String? {
        switch self {
        case .gitUnavailable:
            return "Git / Xcode Command Line Tools are not installed. Install with 'xcode-select --install' to enable version history."
        case .invalidCommitHash(let hash):
            return "Invalid Git commit SHA '\(hash)'."
        case .skillNotInLibrary(let name):
            return "Skill '\(name)' is not in ~/.skillx/library/."
        case .gitCommandFailed(let command, let stderr, let code):
            return "Git command '\(command)' failed (\(code)): \(stderr)"
        }
    }
}

// MARK: - GitHistoryService (Swift Actor — Red-Team F1/F4)

/// Actor-serialized local Git version history for `~/.skillx/library/`.
/// Uses strict secret-blocking `.gitignore`, isolated Git env (no GPG/hook hangs),
/// lossless frontmatter version patching, and clean full-directory restore without ghost files.
public actor GitHistoryService {
    public let paths: SkillXPaths
    private let parser = FrontmatterParser()
    private let driftAnalyzer = DriftAnalyzer()
    private var cachedGitAvailable: Bool?

    /// Strict `.gitignore` ensuring live `.env` credentials and keys are NEVER committed (Red-Team F1).
    public static let strictGitIgnore = """
    # SkillX security-hardened .gitignore — never commit credentials or build artifacts
    .env
    .env.*
    !.env.example
    !.env.sample
    !.env.template
    *.pem
    *.key
    *.p12
    *.pfx
    *.sqlite
    *.sqlite3
    .DS_Store
    __pycache__/
    node_modules/
    .venv/
    .staging-*
    """

    public init(paths: SkillXPaths) {
        self.paths = paths
    }

    // MARK: - Availability Check

    /// Checks whether `/usr/bin/git` and macOS Command Line Tools are functional without triggering GUI install prompts.
    /// Caches positive availability for the actor lifetime so browsing History does not respawn `xcode-select`/`git --version`.
    public func isGitAvailable(forceRefresh: Bool = false) -> Bool {
        if !forceRefresh, cachedGitAvailable == true {
            return true
        }
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: "/usr/bin/git") else {
            cachedGitAvailable = false
            return false
        }
        // `xcode-select -p` exits 0 when CLT or Xcode is configured; prevents `/usr/bin/git` shim dialog
        let clt = runProcess(executable: "/usr/bin/xcode-select", arguments: ["-p"], cwd: nil)
        guard clt.exitCode == 0 else {
            cachedGitAvailable = false
            return false
        }
        let ver = runProcess(executable: "/usr/bin/git", arguments: ["--version"], cwd: nil)
        let ok = ver.exitCode == 0
        cachedGitAvailable = ok
        return ok
    }

    /// Initializes `~/.skillx/library/.git` and ensures `.gitignore` is written and committed.
    public func ensureRepositoryInitialized() throws {
        guard isGitAvailable() else {
            throw GitHistoryError.gitUnavailable
        }
        try paths.ensureDirectories()
        let lib = paths.libraryDirectory
        let gitDir = lib.appendingPathComponent(".git", isDirectory: true)
        let fm = FileManager.default

        if !fm.fileExists(atPath: gitDir.path) {
            try runGit(["init", "-b", "main"], in: lib)
        }

        // Always verify `.gitignore` exists and contains secret exclusions
        let gitignoreURL = lib.appendingPathComponent(".gitignore", isDirectory: false)
        let currentIgnore = try? String(contentsOf: gitignoreURL, encoding: .utf8)
        if currentIgnore != Self.strictGitIgnore {
            try Data(Self.strictGitIgnore.utf8).write(to: gitignoreURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: gitignoreURL.path)
            try runGit(["add", "--", ".gitignore"], in: lib)
            let staged = try runGit(["diff", "--cached", "--name-only", "--", ".gitignore"], in: lib)
            if !staged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try runGit(["commit", "--only", "-m", "chore: enforce SkillX secret-safe .gitignore", "--", ".gitignore"], in: lib)
            }
        }
    }

    // MARK: - Save Snapshot

    /// Saves a Git snapshot of `~/.skillx/library/<skillName>/`.
    /// Optionally updates frontmatter version losslessly (reverting `SKILL.md` if commit fails).
    /// Returns `nil` cleanly if there are no changes to commit.
    @discardableResult
    public func saveSnapshot(
        skillName: SkillName,
        version: String? = nil,
        message: String
    ) throws -> SkillSnapshot? {
        try ensureRepositoryInitialized()
        let lib = paths.libraryDirectory
        let skillDir = lib.appendingPathComponent(skillName.rawValue, isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: skillDir.path) else {
            throw GitHistoryError.skillNotInLibrary(skillName.rawValue)
        }

        let skillMDURL = skillDir.appendingPathComponent("SKILL.md", isDirectory: false)
        var originalSkillMDData: Data?
        var appliedVersion: String?

        if let version, !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let cleanVersion = version.trimmingCharacters(in: .whitespacesAndNewlines)
            if fm.fileExists(atPath: skillMDURL.path),
               let origData = try? Data(contentsOf: skillMDURL),
               let origText = String(data: origData, encoding: .utf8) {
                originalSkillMDData = origData
                let patched = try parser.updateVersion(in: origText, newVersion: cleanVersion)
                try Data(patched.utf8).write(to: skillMDURL, options: .atomic)
                appliedVersion = cleanVersion
            }
        } else if let text = try? String(contentsOf: skillMDURL, encoding: .utf8) {
            appliedVersion = parser.parse(text).version
        }

        do {
            try runGit(["add", "-A", "--", skillName.rawValue], in: lib)
            let staged = try runGit(["diff", "--cached", "--name-only", "--", skillName.rawValue], in: lib)
            guard !staged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                // Nothing changed (e.g. only ignored .env files were touched)
                return nil
            }

            let sanitizedSummary = Self.sanitizeCommitLine(message.isEmpty ? "Snapshot \(skillName.rawValue)" : message)
            var commitMessage = sanitizedSummary
            if let v = appliedVersion, !v.isEmpty {
                let safeVer = Self.sanitizeCommitLine(v)
                commitMessage += "\n\nSkillX-Version: \(safeVer)"
            }

            try runGit(["commit", "--only", "-m", commitMessage, "--", skillName.rawValue], in: lib)
            let sha = try runGit(["rev-parse", "HEAD"], in: lib).trimmingCharacters(in: .whitespacesAndNewlines)
            return SkillSnapshot(
                id: sha,
                version: appliedVersion,
                message: sanitizedSummary,
                date: Date(),
                isCurrent: true
            )
        } catch {
            // Revert SKILL.md if version patch succeeded but commit failed (Red-Team F4)
            if let originalSkillMDData {
                try? originalSkillMDData.write(to: skillMDURL, options: .atomic)
            }
            throw error
        }
    }

    // MARK: - List History

    public func listHistory(skillName: SkillName) throws -> [SkillSnapshot] {
        guard isGitAvailable() else {
            throw GitHistoryError.gitUnavailable
        }
        let lib = paths.libraryDirectory
        let gitDir = lib.appendingPathComponent(".git", isDirectory: true)
        guard FileManager.default.fileExists(atPath: gitDir.path) else {
            return []
        }

        // Check if repo has any commits yet
        let headCheck = runProcess(
            executable: "/usr/bin/git",
            arguments: Self.isolatedGitFlags + ["rev-parse", "--verify", "HEAD"],
            cwd: lib
        )
        guard headCheck.exitCode == 0 else {
            return []
        }

        let format = "%H%x1f%ct%x1f%s%x1f%(trailers:key=SkillX-Version,valueonly=true,separator=)%x1e"
        let output = try runGit(
            ["log", "--format=\(format)", "--", skillName.rawValue],
            in: lib
        )

        let records = output.split(separator: "\u{1E}", omittingEmptySubsequences: true)
        var snapshots: [SkillSnapshot] = []
        for (idx, rec) in records.enumerated() {
            let fields = String(rec).split(separator: "\u{1F}", omittingEmptySubsequences: false)
            guard fields.count >= 3 else { continue }
            let sha = String(fields[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isValidFullSHA(sha) else { continue }
            let ts = TimeInterval(String(fields[1]).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            let subject = String(fields[2]).trimmingCharacters(in: .whitespacesAndNewlines)
            let verRaw = fields.count >= 4 ? String(fields[3]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let version = verRaw.isEmpty ? nil : verRaw

            snapshots.append(SkillSnapshot(
                id: sha,
                version: version,
                message: subject,
                date: Date(timeIntervalSince1970: ts),
                isCurrent: idx == 0
            ))
        }
        return snapshots
    }

    // MARK: - Diff Against Current

    public func diffAgainstCurrent(skillName: SkillName, fromCommit commit: String) throws -> SnapshotDiff {
        guard Self.isValidFullSHA(commit) else {
            throw GitHistoryError.invalidCommitHash(commit)
        }
        try ensureRepositoryInitialized()
        let lib = paths.libraryDirectory
        let skillMDPath = "\(skillName.rawValue)/SKILL.md"

        let oldRes = runProcess(
            executable: "/usr/bin/git",
            arguments: Self.isolatedGitFlags + ["show", "\(commit):\(skillMDPath)"],
            cwd: lib
        )
        let oldText = oldRes.exitCode == 0 ? oldRes.stdout : ""

        let currentURL = lib.appendingPathComponent(skillMDPath)
        let currentText = (try? String(contentsOf: currentURL, encoding: .utf8)) ?? ""

        let diffRows = driftAnalyzer.computeSideBySideDiff(left: oldText, right: currentText)

        let changedRaw = (try? runGit(["diff", "--name-only", commit, "--", skillName.rawValue], in: lib)) ?? ""
        let prefix = skillName.rawValue + "/"
        let changedFiles = changedRaw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 }

        return SnapshotDiff(fromCommit: commit, skillMDDiff: diffRows, changedFiles: changedFiles)
    }

    // MARK: - Restore Snapshot (Ghost-File-Free & Dirty-Edit Safe — Red-Team F4)

    @discardableResult
    public func restoreSnapshot(skillName: SkillName, commit: String) throws -> SkillSnapshot {
        guard Self.isValidFullSHA(commit) else {
            throw GitHistoryError.invalidCommitHash(commit)
        }
        try ensureRepositoryInitialized()
        let lib = paths.libraryDirectory
        let skillDir = lib.appendingPathComponent(skillName.rawValue, isDirectory: true)
        let fm = FileManager.default

        // 1. Verify target commit actually contains `<skillName>/` BEFORE touching working tree (Review #1)
        let treeCheck = try runGit(["ls-tree", "-d", "--name-only", commit, "--", skillName.rawValue], in: lib)
        guard !treeCheck.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GitHistoryError.gitCommandFailed(
                command: "ls-tree",
                stderr: "Commit \(String(commit.prefix(7))) does not contain '\(skillName.rawValue)/'.",
                exitCode: 1
            )
        }

        // 2. Auto-snapshot any dirty edits in `<skillName>/` before restoring so work is never lost
        if fm.fileExists(atPath: skillDir.path) {
            let dirty = try runGit(["status", "--porcelain", "--", skillName.rawValue], in: lib)
            if !dirty.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                _ = try saveSnapshot(skillName: skillName, version: nil, message: "Auto-snapshot before restore")
            }
        }

        // 3. Preserve any ignored sensitive files (e.g. `.env`) outside `<skillName>/` during directory clean
        let preservedSecrets = stashIgnoredSecrets(in: skillDir)

        // 4. Remove tracked AND untracked post-commit ghost files inside `<skillName>/`
        try runGit(["rm", "-rf", "--ignore-unmatch", "--", skillName.rawValue], in: lib)
        if fm.fileExists(atPath: skillDir.path) {
            try fm.removeItem(at: skillDir)
        }

        // 5. Checkout target commit tree for `<skillName>/` (recovering HEAD on any failure — Review #1)
        do {
            try runGit(["checkout", commit, "--", skillName.rawValue], in: lib)
        } catch {
            _ = try? runGit(["reset", "HEAD", "--", skillName.rawValue], in: lib)
            _ = try? runGit(["checkout", "HEAD", "--", skillName.rawValue], in: lib)
            restoreStashedSecrets(preservedSecrets, to: skillDir)
            throw error
        }

        // 6. Restore ignored `.env` files (which stay untracked by `.gitignore`) with 0600 permissions
        restoreStashedSecrets(preservedSecrets, to: skillDir)

        // 7. Determine restored version and commit restore event
        let skillMDURL = skillDir.appendingPathComponent("SKILL.md", isDirectory: false)
        let restoredVersion = (try? String(contentsOf: skillMDURL, encoding: .utf8))
            .flatMap { parser.parse($0).version }
        let shortHash = String(commit.prefix(7))
        let verLabel = restoredVersion.map { "v\($0) " } ?? ""
        let restoreMsg = "Restored from \(verLabel)(\(shortHash))"

        try runGit(["add", "-A", "--", skillName.rawValue], in: lib)
        let staged = try runGit(["diff", "--cached", "--name-only", "--", skillName.rawValue], in: lib)
        if !staged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var fullMsg = restoreMsg
            if let v = restoredVersion {
                fullMsg += "\n\nSkillX-Version: \(Self.sanitizeCommitLine(v))"
            }
            try runGit(["commit", "--only", "-m", fullMsg, "--", skillName.rawValue], in: lib)
        }

        let headSHA = try runGit(["rev-parse", "HEAD"], in: lib).trimmingCharacters(in: .whitespacesAndNewlines)
        return SkillSnapshot(
            id: headSHA,
            version: restoredVersion,
            message: restoreMsg,
            date: Date(),
            isCurrent: true
        )
    }

    // MARK: - Deletion Commit

    public func recordDeletion(skillName: SkillName) throws {
        guard isGitAvailable() else { return }
        let lib = paths.libraryDirectory
        guard FileManager.default.fileExists(atPath: lib.appendingPathComponent(".git").path) else {
            return
        }
        try runGit(["rm", "-rf", "--ignore-unmatch", "--", skillName.rawValue], in: lib)
        let staged = try runGit(["diff", "--cached", "--name-only", "--", skillName.rawValue], in: lib)
        if !staged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try runGit(["commit", "--only", "-m", "Removed \(skillName.rawValue) (moved to Trash)", "--", skillName.rawValue], in: lib)
        }
    }

    // MARK: - Helpers

    private static let isolatedGitFlags: [String] = [
        "-c", "commit.gpgsign=false",
        "-c", "core.hooksPath=/dev/null",
        "-c", "core.fsmonitor=false",
        "-c", "user.name=SkillX",
        "-c", "user.email=skillx@local"
    ]

    @discardableResult
    private func runGit(_ args: [String], in directory: URL) throws -> String {
        let result = runProcess(
            executable: "/usr/bin/git",
            arguments: Self.isolatedGitFlags + args,
            cwd: directory
        )
        if result.exitCode != 0 {
            throw GitHistoryError.gitCommandFailed(
                command: args.first ?? "git",
                stderr: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines),
                exitCode: result.exitCode
            )
        }
        return result.stdout
    }

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private func runProcess(executable: String, arguments: [String], cwd: URL?) -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let cwd {
            process.currentDirectoryURL = cwd
        }
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": paths.homeDirectory.path,
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_AUTHOR_NAME": "SkillX",
            "GIT_AUTHOR_EMAIL": "skillx@local",
            "GIT_COMMITTER_NAME": "SkillX",
            "GIT_COMMITTER_EMAIL": "skillx@local",
            "LC_ALL": "C"
        ]

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return ProcessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        // Drain stdout and stderr concurrently to avoid >64 KB pipe buffer deadlocks (Review #18)
        let group = DispatchGroup()
        let outBox = PipeDataBox()
        let errBox = PipeDataBox()

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outBox.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        group.wait()
        process.waitUntilExit()

        return ProcessResult(
            exitCode: process.terminationStatus,
            stdout: String(data: outBox.data, encoding: .utf8) ?? "",
            stderr: String(data: errBox.data, encoding: .utf8) ?? ""
        )
    }

    private final class PipeDataBox: @unchecked Sendable {
        var data = Data()
    }

    /// Collects ignored sensitive regular files strictly inside `skillDir` using `lstat`
    /// (never follows symlinks, enforces cycle & depth guards — Review #1).
    private func stashIgnoredSecrets(in skillDir: URL) -> [(relativePath: String, data: Data, perms: Int)] {
        let fm = FileManager.default
        var rootStat = stat()
        guard lstat(skillDir.path, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return []
        }

        struct DirID: Hashable { let dev: dev_t; let ino: ino_t }
        var visited = Set<DirID>()
        var stashed: [(String, Data, Int)] = []

        func walk(_ dir: URL, rel: String, depth: Int) {
            guard depth <= DirectoryScanner.maxTreeDepth else { return }
            var dirSt = stat()
            guard lstat(dir.path, &dirSt) == 0, (dirSt.st_mode & S_IFMT) == S_IFDIR else { return }
            guard visited.insert(DirID(dev: dirSt.st_dev, ino: dirSt.st_ino)).inserted else { return }

            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: []) else {
                return
            }
            for item in items {
                let name = item.lastPathComponent
                if name == ".git" { continue }
                let nextRel = rel.isEmpty ? name : "\(rel)/\(name)"
                var st = stat()
                guard lstat(item.path, &st) == 0 else { continue }
                let mode = st.st_mode & S_IFMT
                if mode == S_IFLNK {
                    // Never follow symlinks when stashing secrets (prevents external secret exfiltration)
                    continue
                } else if mode == S_IFDIR {
                    walk(item, rel: nextRel, depth: depth + 1)
                } else if mode == S_IFREG,
                          DirectoryScanner.isSensitiveFileName(name),
                          let data = try? Data(contentsOf: item) {
                    let perms = Int(st.st_mode & 0o777) & 0o600
                    stashed.append((nextRel, data, perms == 0 ? 0o600 : perms))
                }
            }
        }
        walk(skillDir, rel: "", depth: 0)
        return stashed
    }

    /// Writes stashed secret files atomically with `0600` permissions from creation (never world-readable umask — Review #1).
    private func restoreStashedSecrets(_ stashed: [(relativePath: String, data: Data, perms: Int)], to skillDir: URL) {
        let fm = FileManager.default
        for item in stashed {
            let dest = skillDir.appendingPathComponent(item.relativePath)
            let parent = dest.deletingLastPathComponent()
            try? fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let tmp = parent.appendingPathComponent(".\(dest.lastPathComponent).tmp-\(UUID().uuidString)")
            fm.createFile(atPath: tmp.path, contents: item.data, attributes: [.posixPermissions: item.perms])
            try? fm.setAttributes([.posixPermissions: item.perms], ofItemAtPath: tmp.path)
            if fm.fileExists(atPath: dest.path) {
                _ = try? fm.replaceItemAt(dest, withItemAt: tmp)
            } else {
                try? fm.moveItem(at: tmp, to: dest)
            }
            try? fm.setAttributes([.posixPermissions: item.perms], ofItemAtPath: dest.path)
        }
    }

    public static func isValidFullSHA(_ sha: String) -> Bool {
        guard sha.count == 40 else { return false }
        return sha.unicodeScalars.allSatisfy { s in
            (s.value >= 0x30 && s.value <= 0x39) || (s.value >= 0x61 && s.value <= 0x66)
        }
    }

    private static func sanitizeCommitLine(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r", with: " ")
           .replacingOccurrences(of: "\n", with: " ")
           .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
