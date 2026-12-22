import Foundation
import CryptoKit
import Darwin
import os

// MARK: - GitRepositoryInfo

public struct GitRepositoryInfo: Hashable, Sendable {
    public let gitTopLevel: URL
    public let gitDir: URL
    public let gitCommonDir: URL
    public let currentBranch: String?

    public init(gitTopLevel: URL, gitDir: URL, gitCommonDir: URL, currentBranch: String?) {
        self.gitTopLevel = gitTopLevel
        self.gitDir = gitDir
        self.gitCommonDir = gitCommonDir
        self.currentBranch = currentBranch
    }
}

public enum GitExcludeError: Error, LocalizedError, Equatable, Sendable {
    case notAGitRepository(String)
    case unsafeGitDirectory(String)
    case symlinkedExcludePath(String)
    case pathOutsideRepository(String)
    case invalidPattern(String)

    public var errorDescription: String? {
        switch self {
        case .notAGitRepository(let path):
            return "'\(path)' is not inside a Git repository."
        case .unsafeGitDirectory(let path):
            return "Git metadata directory '\(path)' failed safety validation."
        case .symlinkedExcludePath(let path):
            return "Refused writing exclude file: '\(path)' is a symlink or escapes gitCommonDir."
        case .pathOutsideRepository(let path):
            return "Path '\(path)' is outside the Git repository top-level."
        case .invalidPattern(let pattern):
            return "Refused invalid exclude pattern '\(pattern)'."
        }
    }
}

// MARK: - GitProjectHelper (Red-Team S2 / F1 / F4)

/// Safe, read-mostly Git helper for project-scope skill inspection and idempotent,
/// worktree-safe `<gitCommonDir>/info/exclude` management.
public struct GitProjectHelper: Sendable {
    private static let gitExecutable = "/usr/bin/git"

    /// Resolves Git repository metadata (`gitTopLevel`, `gitDir`, `gitCommonDir`, `currentBranch`)
    /// without invoking external processes (supports standard `.git/` directories, linked Git
    /// worktrees via `.git` `gitdir:` + `commondir`, and monorepo subdirectories).
    /// Validates `gitCommonDir` contains real `HEAD` + `objects/` structure (Red-Team S2).
    public static func resolveRepository(for projectRoot: URL) -> GitRepositoryInfo? {
        let fm = FileManager.default
        let canonicalProject = RootPathValidator.canonicalize(projectRoot)
        var cursor = canonicalProject

        while true {
            let dotGit = cursor.appendingPathComponent(".git", isDirectory: false)
            var st = stat()
            if lstat(dotGit.path, &st) == 0 {
                let mode = st.st_mode & S_IFMT
                if mode == S_IFDIR {
                    let gitDir = RootPathValidator.canonicalize(dotGit)
                    guard isValidGitCommonDir(gitDir) else { return nil }
                    let branch = readHeadBranch(in: gitDir)
                    return GitRepositoryInfo(
                        gitTopLevel: cursor,
                        gitDir: gitDir,
                        gitCommonDir: gitDir,
                        currentBranch: branch
                    )
                } else if mode == S_IFREG {
                    // Linked worktree or submodule `.git` file: `gitdir: <path>`
                    guard let content = try? String(contentsOf: dotGit, encoding: .utf8) else {
                        return nil
                    }
                    let firstLine = content
                        .components(separatedBy: .newlines)
                        .first?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard firstLine.hasPrefix("gitdir:") else { return nil }
                    let rawGitDir = String(firstLine.dropFirst("gitdir:".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !rawGitDir.isEmpty else { return nil }

                    let resolvedGitDirURL: URL
                    if rawGitDir.hasPrefix("/") {
                        resolvedGitDirURL = RootPathValidator.canonicalize(URL(fileURLWithPath: rawGitDir, isDirectory: true))
                    } else {
                        resolvedGitDirURL = RootPathValidator.canonicalize(cursor.appendingPathComponent(rawGitDir, isDirectory: true))
                    }

                    // Validate per-worktree gitDir has a `HEAD` file
                    guard fm.fileExists(atPath: resolvedGitDirURL.appendingPathComponent("HEAD").path) else {
                        return nil
                    }

                    // Resolve `commondir` if present (Git linked worktrees read `<gitCommonDir>/info/exclude` — Red-Team F1)
                    let commonDirFile = resolvedGitDirURL.appendingPathComponent("commondir", isDirectory: false)
                    let gitCommonDir: URL
                    if fm.fileExists(atPath: commonDirFile.path),
                       let rawCommon = try? String(contentsOf: commonDirFile, encoding: .utf8)
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                       !rawCommon.isEmpty {
                        if rawCommon.hasPrefix("/") {
                            gitCommonDir = RootPathValidator.canonicalize(URL(fileURLWithPath: rawCommon, isDirectory: true))
                        } else {
                            gitCommonDir = RootPathValidator.canonicalize(resolvedGitDirURL.appendingPathComponent(rawCommon, isDirectory: true))
                        }
                    } else {
                        gitCommonDir = resolvedGitDirURL
                    }

                    guard isValidGitCommonDir(gitCommonDir) else { return nil }
                    let branch = readHeadBranch(in: resolvedGitDirURL)
                    return GitRepositoryInfo(
                        gitTopLevel: cursor,
                        gitDir: resolvedGitDirURL,
                        gitCommonDir: gitCommonDir,
                        currentBranch: branch
                    )
                }
                // Reject symlinked `.git` (Red-Team S2)
                return nil
            }

            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path {
                return nil
            }
            cursor = parent
        }
    }

    /// Batched read-only Git tracking probe for discovered skill paths relative to `projectRoot`.
    /// Hardened against `core.fsmonitor` / hooks RCE (Red-Team S2) and bounded by `timeoutSeconds` (Red-Team F4).
    public static func inspectGitStates(
        projectRoot: URL,
        relativePaths: [String],
        timeoutSeconds: TimeInterval = 2.0
    ) -> [String: GitTrackingState] {
        guard !relativePaths.isEmpty else { return [:] }
        guard let repo = resolveRepository(for: projectRoot) else {
            return Dictionary(uniqueKeysWithValues: relativePaths.map { ($0, .nonGitRepo) })
        }
        guard FileManager.default.isExecutableFile(atPath: gitExecutable) else {
            return Dictionary(uniqueKeysWithValues: relativePaths.map { ($0, .unknown) })
        }

        let canonicalProject = RootPathValidator.canonicalize(projectRoot)
        let projectPrefix = relativePathFrom(base: repo.gitTopLevel, to: canonicalProject)

        // Map project-relative path -> gitTopLevel-relative path
        var repoRelByProjectRel: [String: String] = [:]
        var allRepoRels: [String] = []
        for projRel in relativePaths {
            let trimmed = projRel.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !trimmed.isEmpty else { continue }
            let anchored = projectPrefix.isEmpty ? trimmed : "\(projectPrefix)/\(trimmed)"
            repoRelByProjectRel[projRel] = anchored
            allRepoRels.append(anchored)
        }
        guard !allRepoRels.isEmpty else { return [:] }

        // 1. Check tracked files via `git ls-files -z -- <paths>`
        let lsResult = runHardenedGit(
            workingDir: repo.gitTopLevel,
            args: ["ls-files", "-z", "--"] + allRepoRels,
            stdinData: nil,
            timeoutSeconds: timeoutSeconds
        )
        guard lsResult.completed else {
            return Dictionary(uniqueKeysWithValues: relativePaths.map { ($0, .unknown) })
        }

        let trackedFiles = Set(parseNulSeparated(lsResult.stdout))

        // Identify which candidate paths have at least one tracked entry (exact symlink or files inside dir)
        var states: [String: GitTrackingState] = [:]
        var nonTrackedRepoRels: [String] = []
        for projRel in relativePaths {
            guard let anchored = repoRelByProjectRel[projRel] else {
                states[projRel] = .unknown
                continue
            }
            let prefix = anchored + "/"
            let isTracked = trackedFiles.contains(anchored) || trackedFiles.contains(where: { $0.hasPrefix(prefix) })
            if isTracked {
                states[projRel] = .tracked
            } else {
                nonTrackedRepoRels.append(anchored)
            }
        }

        // 2. Check ignored/excluded paths via single `git check-ignore -z --stdin`
        if !nonTrackedRepoRels.isEmpty {
            let stdinString = nonTrackedRepoRels.joined(separator: "\0") + "\0"
            let ignoreResult = runHardenedGit(
                workingDir: repo.gitTopLevel,
                args: ["check-ignore", "-z", "--stdin"],
                stdinData: Data(stdinString.utf8),
                timeoutSeconds: timeoutSeconds
            )
            // `git check-ignore` exits 0 (some ignored) or 1 (none ignored); timeout or other exit codes -> .unknown (Review PR#2 #2)
            guard ignoreResult.completed && (ignoreResult.exitCode == 0 || ignoreResult.exitCode == 1) else {
                for projRel in relativePaths where states[projRel] == nil {
                    states[projRel] = .unknown
                }
                return states
            }
            let ignoredSet = Set(parseNulSeparated(ignoreResult.stdout))
            for projRel in relativePaths where states[projRel] == nil {
                if let anchored = repoRelByProjectRel[projRel] {
                    states[projRel] = ignoredSet.contains(anchored) ? .ignoredOrExcluded : .untracked
                } else {
                    states[projRel] = .unknown
                }
            }
        }

        return states
    }

    // MARK: - Worktree-Safe `.git/info/exclude` Management (Red-Team S2 / F1)

    /// Adds or removes a `projectRelativePath` inside SkillX's project-hash-namespaced marker block
    /// in `<gitCommonDir>/info/exclude` (never touches team `.gitignore`).
    public static func syncExcludeEntry(
        projectRoot: URL,
        projectRelativePath: String,
        present: Bool
    ) throws {
        guard let repo = resolveRepository(for: projectRoot) else {
            throw GitExcludeError.notAGitRepository(projectRoot.path)
        }
        let canonicalProject = RootPathValidator.canonicalize(projectRoot)
        let projectPrefix = relativePathFrom(base: repo.gitTopLevel, to: canonicalProject)
        let cleanedRel = projectRelativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanedRel.isEmpty else {
            throw GitExcludeError.pathOutsideRepository(projectRelativePath)
        }
        // Reject newlines, control chars, null bytes, backslashes, or `..` traversal (Review #5)
        let hasInvalidScalar = cleanedRel.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F || scalar == "\\"
        }
        let segments = cleanedRel.split(separator: "/")
        if hasInvalidScalar || segments.contains("..") || segments.contains(".") {
            throw GitExcludeError.invalidPattern(projectRelativePath)
        }
        let pattern = "/" + (projectPrefix.isEmpty ? cleanedRel : "\(projectPrefix)/\(cleanedRel)")

        let excludeURL = try validatedExcludeFileURL(in: repo.gitCommonDir)
        let fm = FileManager.default
        let fileExists = fm.fileExists(atPath: excludeURL.path)
        if !present && !fileExists {
            return
        }
        // Fail loudly if existing exclude file is unreadable/non-UTF8 instead of wiping user rules (Review #5)
        let existingContent: String = fileExists
            ? try String(contentsOf: excludeURL, encoding: .utf8)
            : ""

        let (startMarker, endMarker) = markerPair(for: canonicalProject)
        let updated = rewriteMarkerBlock(
            content: existingContent,
            startMarker: startMarker,
            endMarker: endMarker,
            entry: pattern,
            present: present
        )

        if updated == existingContent && fileExists {
            return
        }

        let infoDir = excludeURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: infoDir.path) {
            try fm.createDirectory(at: infoDir, withIntermediateDirectories: true)
        }
        // Re-validate after creating infoDir
        _ = try validatedExcludeFileURL(in: repo.gitCommonDir)

        let tempURL = infoDir.appendingPathComponent(".exclude.skillx.tmp-\(UUID().uuidString)")
        let data = Data(updated.utf8)
        try data.write(to: tempURL, options: .atomic)
        do {
            if fm.fileExists(atPath: excludeURL.path) {
                _ = try fm.replaceItemAt(excludeURL, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: excludeURL)
            }
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    /// Reads the entries currently managed by SkillX for `projectRoot` in `<gitCommonDir>/info/exclude`.
    public static func managedExcludeEntries(projectRoot: URL) -> [String] {
        guard let repo = resolveRepository(for: projectRoot),
              let excludeURL = try? validatedExcludeFileURL(in: repo.gitCommonDir),
              let content = try? String(contentsOf: excludeURL, encoding: .utf8) else {
            return []
        }
        let canonicalProject = RootPathValidator.canonicalize(projectRoot)
        let (startMarker, endMarker) = markerPair(for: canonicalProject)
        let lines = content.components(separatedBy: "\n")
        guard let startIdx = lines.firstIndex(of: startMarker),
              let endIdx = lines[(startIdx + 1)...].firstIndex(of: endMarker) else {
            return []
        }
        return lines[(startIdx + 1)..<endIdx]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    // MARK: - Internal Helpers

    private static func isValidGitCommonDir(_ url: URL) -> Bool {
        let fm = FileManager.default
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            return false
        }
        var objectsIsDir: ObjCBool = false
        let hasObjects = fm.fileExists(
            atPath: url.appendingPathComponent("objects").path,
            isDirectory: &objectsIsDir
        ) && objectsIsDir.boolValue
        let hasHead = fm.fileExists(atPath: url.appendingPathComponent("HEAD").path)
        return hasObjects && hasHead
    }

    private static func readHeadBranch(in gitDir: URL) -> String? {
        let headURL = gitDir.appendingPathComponent("HEAD", isDirectory: false)
        guard let raw = try? String(contentsOf: headURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if raw.hasPrefix("ref: refs/heads/") {
            return String(raw.dropFirst("ref: refs/heads/".count))
        }
        if raw.hasPrefix("ref: ") {
            return String(raw.dropFirst("ref: ".count))
        }
        return String(raw.prefix(7))
    }

    /// Ensures `<gitCommonDir>/info` and `<gitCommonDir>/info/exclude` are not symlinks
    /// and resolve canonically inside `gitCommonDir` (Red-Team S2).
    private static func validatedExcludeFileURL(in gitCommonDir: URL) throws -> URL {
        let canonicalCommon = RootPathValidator.canonicalize(gitCommonDir)
        let commonPrefix = canonicalCommon.path.hasSuffix("/") ? canonicalCommon.path : canonicalCommon.path + "/"

        let infoDir = canonicalCommon.appendingPathComponent("info", isDirectory: true)
        var infoStat = stat()
        if lstat(infoDir.path, &infoStat) == 0 {
            if (infoStat.st_mode & S_IFMT) == S_IFLNK || (infoStat.st_mode & S_IFMT) != S_IFDIR {
                throw GitExcludeError.symlinkedExcludePath(infoDir.path)
            }
        }

        let excludeURL = infoDir.appendingPathComponent("exclude", isDirectory: false)
        var exStat = stat()
        if lstat(excludeURL.path, &exStat) == 0 {
            if (exStat.st_mode & S_IFMT) == S_IFLNK || (exStat.st_mode & S_IFMT) != S_IFREG {
                throw GitExcludeError.symlinkedExcludePath(excludeURL.path)
            }
        }

        let canonicalExclude = RootPathValidator.canonicalize(excludeURL)
        guard canonicalExclude.path.hasPrefix(commonPrefix) else {
            throw GitExcludeError.symlinkedExcludePath(excludeURL.path)
        }
        return excludeURL
    }

    private static func markerPair(for canonicalProject: URL) -> (String, String) {
        let digest = SHA256.hash(data: Data(canonicalProject.path.utf8))
        let hex8 = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return (
            "# >>> SkillX managed personal mounts [\(hex8)]",
            "# <<< SkillX managed personal mounts [\(hex8)]"
        )
    }

    private static func rewriteMarkerBlock(
        content: String,
        startMarker: String,
        endMarker: String,
        entry: String,
        present: Bool
    ) -> String {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.isEmpty ? [] : normalized.components(separatedBy: "\n")
        if lines.last == "" {
            lines.removeLast()
        }

        if let startIdx = lines.firstIndex(of: startMarker),
           let endIdx = lines[(startIdx + 1)...].firstIndex(of: endMarker) {
            var blockEntries = lines[(startIdx + 1)..<endIdx]
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if present {
                if !blockEntries.contains(entry) {
                    blockEntries.append(entry)
                    blockEntries.sort()
                }
            } else {
                blockEntries.removeAll { $0 == entry }
            }

            if blockEntries.isEmpty {
                lines.removeSubrange(startIdx...endIdx)
            } else {
                lines.replaceSubrange(startIdx...endIdx, with: [startMarker] + blockEntries + [endMarker])
            }
        } else if present {
            if !lines.isEmpty && !(lines.last?.isEmpty ?? true) {
                lines.append("")
            }
            lines.append(startMarker)
            lines.append(entry)
            lines.append(endMarker)
        }

        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    private static func relativePathFrom(base: URL, to descendant: URL) -> String {
        let basePath = RootPathValidator.canonicalize(base).path
        let targetPath = RootPathValidator.canonicalize(descendant).path
        if basePath == targetPath { return "" }
        let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
        if targetPath.hasPrefix(prefix) {
            return String(targetPath.dropFirst(prefix.count))
        }
        return ""
    }

    private struct GitCommandOutput {
        let completed: Bool
        let exitCode: Int32
        let stdout: Data
    }

    private static func runHardenedGit(
        workingDir: URL,
        args: [String],
        stdinData: Data?,
        timeoutSeconds: TimeInterval
    ) -> GitCommandOutput {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: gitExecutable)
        proc.currentDirectoryURL = workingDir
        // Hardened config flags against untrusted repo hooks / fsmonitor RCE (Red-Team S2)
        proc.arguments = [
            "-c", "core.fsmonitor=false",
            "-c", "core.hooksPath=/dev/null",
            "-c", "protocol.ext.allow=never"
        ] + args

        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        var inPipe: Pipe?
        if stdinData != nil {
            let p = Pipe()
            proc.standardInput = p
            inPipe = p
        }

        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }

        // Track EOF on stdout & stderr via DispatchGroup so every byte is drained in exact order
        // before returning, without racing `readDataToEndOfFile()` or crashing on concurrent close (Review PR#2 #2).
        struct PipeCollectorState {
            var stdout = Data()
            var stdoutClosed = false
            var stderrClosed = false
        }
        let collectorLock = OSAllocatedUnfairLock(initialState: PipeCollectorState())
        let eofGroup = DispatchGroup()
        eofGroup.enter() // stdout
        eofGroup.enter() // stderr

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                let shouldLeave = collectorLock.withLock { state -> Bool in
                    guard !state.stdoutClosed else { return false }
                    state.stdoutClosed = true
                    return true
                }
                if shouldLeave { eofGroup.leave() }
            } else {
                collectorLock.withLock { $0.stdout.append(chunk) }
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            if handle.availableData.isEmpty {
                handle.readabilityHandler = nil
                let shouldLeave = collectorLock.withLock { state -> Bool in
                    guard !state.stderrClosed else { return false }
                    state.stderrClosed = true
                    return true
                }
                if shouldLeave { eofGroup.leave() }
            }
        }

        let deadline = DispatchTime.now() + timeoutSeconds

        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let leaves = collectorLock.withLock { state -> Int in
                var n = 0
                if !state.stdoutClosed { state.stdoutClosed = true; n += 1 }
                if !state.stderrClosed { state.stderrClosed = true; n += 1 }
                return n
            }
            for _ in 0..<leaves { eofGroup.leave() }
            return GitCommandOutput(completed: false, exitCode: -1, stdout: Data())
        }

        if let stdinData, let inPipe {
            DispatchQueue.global(qos: .userInitiated).async {
                // Throwing Swift API avoids uncatchable ObjC NSFileHandleOperationException on broken pipe
                try? inPipe.fileHandleForWriting.write(contentsOf: stdinData)
                try? inPipe.fileHandleForWriting.close()
            }
        }

        let waitResult = sem.wait(timeout: deadline)
        if waitResult == .timedOut {
            proc.terminate()
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return GitCommandOutput(completed: false, exitCode: -1, stdout: Data())
        }

        // Wait for kernel pipe EOF notifications (instantaneous after process exit) so stdout is complete
        let eofResult = eofGroup.wait(timeout: max(deadline, .now() + 0.5))
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil

        guard eofResult == .success else {
            return GitCommandOutput(completed: false, exitCode: -1, stdout: Data())
        }
        let finalStdout = collectorLock.withLock { $0.stdout }
        return GitCommandOutput(completed: true, exitCode: proc.terminationStatus, stdout: finalStdout)
    }

    private static func parseNulSeparated(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        return data.split(separator: 0).compactMap { String(data: Data($0), encoding: .utf8) }
    }
}
