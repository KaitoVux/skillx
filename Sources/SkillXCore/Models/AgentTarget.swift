import Foundation

// MARK: - AgentTarget

/// Declarative definition of an AI coding agent's global skills directory.
public struct AgentTarget: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public var displayName: String
    /// Path string (may start with `~/` or be an absolute path).
    public var skillsPath: String
    /// Verified symlink mount compatibility. If false, SkillX treats this root as read-only/manual (Red-Team F11).
    public var supportsSymlinkMount: Bool
    public var isEnabled: Bool
    public var isCustom: Bool
    /// Other `AgentTarget.id` roots that this runtime also reads automatically (e.g. Codex reads `agents-shared`).
    public var inheritedRootIds: [String]

    public init(
        id: String,
        displayName: String,
        skillsPath: String,
        supportsSymlinkMount: Bool = true,
        isEnabled: Bool = true,
        isCustom: Bool = false,
        inheritedRootIds: [String] = []
    ) {
        self.id = id
        self.displayName = displayName
        self.skillsPath = skillsPath
        self.supportsSymlinkMount = supportsSymlinkMount
        self.isEnabled = isEnabled
        self.isCustom = isCustom
        self.inheritedRootIds = inheritedRootIds
    }

    private enum CodingKeys: String, CodingKey {
        case id, displayName, skillsPath, supportsSymlinkMount, isEnabled, isCustom, inheritedRootIds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        self.id = id
        self.displayName = try c.decode(String.self, forKey: .displayName)
        self.skillsPath = try c.decode(String.self, forKey: .skillsPath)
        self.supportsSymlinkMount = try c.decodeIfPresent(Bool.self, forKey: .supportsSymlinkMount) ?? true
        self.isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        self.isCustom = try c.decodeIfPresent(Bool.self, forKey: .isCustom) ?? false
        if let decoded = try c.decodeIfPresent([String].self, forKey: .inheritedRootIds) {
            self.inheritedRootIds = decoded
        } else {
            // Backwards-compatible migration for existing settings.json written before `inheritedRootIds`
            self.inheritedRootIds = (id == "codex") ? ["agents-shared"] : []
        }
    }

    /// Resolves `~` against an injectable `homeDirectory` (never hardcoded to real `$HOME` during tests).
    public func resolvedURL(homeDirectory: URL) -> URL {
        RootPathValidator.expandPath(skillsPath, homeDirectory: homeDirectory)
    }

    /// Default declarative registry of supported global agent roots.
    /// Symlink probe verified live symlinks in Claude Code (16), Agents Shared (1),
    /// Antigravity CLI (1), Gemini Config (13), Codex (6); OpenCode & Cursor resolve POSIX symlinks natively.
    public static func defaultRegistry() -> [AgentTarget] {
        [
            AgentTarget(
                id: "claude-code",
                displayName: "Claude Code",
                skillsPath: "~/.claude/skills",
                supportsSymlinkMount: true,
                isEnabled: true,
                isCustom: false
            ),
            AgentTarget(
                id: "agents-shared",
                displayName: "Agents Shared",
                skillsPath: "~/.agents/skills",
                supportsSymlinkMount: true,
                isEnabled: true,
                isCustom: false
            ),
            AgentTarget(
                id: "antigravity-cli",
                displayName: "Antigravity CLI",
                skillsPath: "~/.gemini/antigravity-cli/skills",
                supportsSymlinkMount: true,
                isEnabled: true,
                isCustom: false
            ),
            AgentTarget(
                id: "gemini-config",
                displayName: "Gemini Config",
                skillsPath: "~/.gemini/config/skills",
                supportsSymlinkMount: true,
                isEnabled: true,
                isCustom: false
            ),
            AgentTarget(
                id: "codex",
                displayName: "Codex",
                skillsPath: "~/.codex/skills",
                supportsSymlinkMount: true,
                isEnabled: true,
                isCustom: false,
                inheritedRootIds: ["agents-shared"]
            ),
            AgentTarget(
                id: "opencode",
                displayName: "OpenCode",
                skillsPath: "~/.config/opencode/skills",
                supportsSymlinkMount: true,
                isEnabled: true,
                isCustom: false
            ),
            AgentTarget(
                id: "cursor",
                displayName: "Cursor",
                skillsPath: "~/.cursor/skills",
                supportsSymlinkMount: true,
                isEnabled: true,
                isCustom: false
            )
        ]
    }
}

// MARK: - RootPathValidator (Red-Team F12)

public enum RootPathValidationError: Error, LocalizedError, Equatable, Sendable {
    case emptyPath
    case relativePathNotAllowed(String)
    case forbiddenSystemOrSensitivePath(String)
    case forbiddenSkillXOrAgentKitPath(String)
    case overlappingRoot(candidate: String, existing: String)
    case duplicateProjectRoot(String)
    case notADirectory(String)
    case invalidRelativeSkillsPath(String)

    public var errorDescription: String? {
        switch self {
        case .emptyPath:
            return "Directory path cannot be empty."
        case .relativePathNotAllowed(let path):
            return "Path '\(path)' must be an absolute path or start with '~/'."
        case .forbiddenSystemOrSensitivePath(let path):
            return "Path '\(path)' is a protected system, home, global agent, or credential directory and cannot be used."
        case .forbiddenSkillXOrAgentKitPath(let path):
            return "Path '\(path)' overlaps with SkillX internal storage or AgentKit state."
        case .overlappingRoot(let candidate, let existing):
            return "Path '\(candidate)' overlaps with existing root '\(existing)'."
        case .duplicateProjectRoot(let path):
            return "Project '\(path)' is already registered in SkillX."
        case .notADirectory(let path):
            return "Path '\(path)' does not exist or is not a directory."
        case .invalidRelativeSkillsPath(let path):
            return "Relative project skills path '\(path)' is invalid or unsafe."
        }
    }
}

/// Canonical root path validator enforcing denylists and non-overlapping invariants (Red-Team F12).
public struct RootPathValidator: Sendable {
    public let homeDirectory: URL
    public let skillxRoot: URL

    public init(homeDirectory: URL, skillxRoot: URL) {
        self.homeDirectory = Self.canonicalize(homeDirectory)
        self.skillxRoot = Self.canonicalize(skillxRoot)
    }

    public static func expandPath(_ rawPath: String, homeDirectory: URL) -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" {
            return canonicalize(homeDirectory)
        }
        if trimmed.hasPrefix("~/") {
            let suffix = String(trimmed.dropFirst(2))
            return canonicalize(homeDirectory.appendingPathComponent(suffix, isDirectory: true))
        }
        return canonicalize(URL(fileURLWithPath: trimmed, isDirectory: true))
    }

    /// Resolves symlinks (including dangling symlinks and POSIX `..` after symlink expansion!)
    /// using a left-to-right component walker that never collapses `..` lexically before
    /// expanding symlinks (Review PR#2 C1).
    public static func canonicalize(_ url: URL) -> URL {
        canonicalizeInternal(url, maxSymlinkHops: 40).url
    }

    /// Resolves symlinks up to 40 hops (above POSIX `MAXSYMLINKS = 32`) using a strict POSIX
    /// left-to-right walker and reports `fullyResolved == false` on hop exhaustion or `readlink` failure.
    public static func canonicalizeStrict(_ url: URL) -> (url: URL, fullyResolved: Bool) {
        let res = canonicalizeInternal(url, maxSymlinkHops: 40)
        if !res.fullyResolved {
            return (res.url, false)
        }
        var st = stat()
        if lstat(res.url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            return (res.url, false)
        }
        return (res.url, true)
    }

    private static func canonicalizeInternal(_ url: URL, maxSymlinkHops: Int) -> (url: URL, fullyResolved: Bool) {
        let fm = FileManager.default
        let rawPath = url.path
        var remaining = rawPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        var resolved: [String] = []
        var hopsLeft = maxSymlinkHops

        // Reverse remaining so we can pop from the end in O(1)
        remaining.reverse()

        while let component = remaining.popLast() {
            if component.isEmpty || component == "." {
                continue
            }
            if component == ".." {
                if !resolved.isEmpty {
                    resolved.removeLast()
                }
                continue
            }

            let candidatePath = "/" + (resolved + [component]).joined(separator: "/")
            var st = stat()
            if lstat(candidatePath, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                guard hopsLeft > 0 else {
                    let partial = "/" + (resolved + [component] + remaining.reversed()).joined(separator: "/")
                    return (URL(fileURLWithPath: partial), false)
                }
                hopsLeft -= 1

                guard let rawDest = try? fm.destinationOfSymbolicLink(atPath: candidatePath) else {
                    let partial = "/" + (resolved + [component] + remaining.reversed()).joined(separator: "/")
                    return (URL(fileURLWithPath: partial), false)
                }

                if rawDest.hasPrefix("/") {
                    resolved.removeAll(keepingCapacity: true)
                }
                let destComponents = rawDest
                    .split(separator: "/", omittingEmptySubsequences: true)
                    .map(String.init)
                // Push destination components in reverse order so the first segment is processed next
                for seg in destComponents.reversed() {
                    remaining.append(seg)
                }
            } else {
                resolved.append(component)
            }
        }

        var finalPath = resolved.isEmpty ? "/" : "/" + resolved.joined(separator: "/")
        // Match Foundation's `URL.resolvingSymlinksInPath()` macOS normalization for `/private/{var,tmp,etc}`
        for sysPrefix in ["/private/var", "/private/tmp", "/private/etc"] {
            if finalPath == sysPrefix || finalPath.hasPrefix(sysPrefix + "/") {
                finalPath = String(finalPath.dropFirst("/private".count))
                break
            }
        }
        return (URL(fileURLWithPath: finalPath), true)
    }

    /// Validates a single candidate root path against the denylist and optional peer roots.
    public func validate(
        rawPath: String,
        againstExisting existingRawPaths: [String] = []
    ) throws -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RootPathValidationError.emptyPath
        }
        guard trimmed == "~" || trimmed.hasPrefix("~/") || trimmed.hasPrefix("/") else {
            throw RootPathValidationError.relativePathNotAllowed(trimmed)
        }

        let candidate = Self.expandPath(trimmed, homeDirectory: homeDirectory)
        let candidatePath = normalizePathString(candidate.path)
        let homePath = normalizePathString(homeDirectory.path)
        let skillxPath = normalizePathString(skillxRoot.path)

        // 1. Reject filesystem root and home root directly
        if candidatePath == "/" || candidatePath == homePath {
            throw RootPathValidationError.forbiddenSystemOrSensitivePath(candidatePath)
        }

        // 2. Reject system directories (exact or descendants)
        let forbiddenSystemPrefixes = [
            "/System",
            "/usr",
            "/bin",
            "/sbin",
            "/etc",
            "/private/etc",
            "/Library",
            "/Applications",
            "/Volumes",
            "/dev",
            "/proc"
        ]
        for prefix in forbiddenSystemPrefixes {
            if isSameOrDescendant(candidatePath, of: prefix) {
                throw RootPathValidationError.forbiddenSystemOrSensitivePath(candidatePath)
            }
        }
        // Reject /var directly (while still permitting /private/var/folders/... temp test paths!)
        if candidatePath == "/var" || candidatePath == "/private/var" || candidatePath == "/private" {
            throw RootPathValidationError.forbiddenSystemOrSensitivePath(candidatePath)
        }

        // 3. Reject sensitive credential directories under home (exact or descendants)
        let sensitiveHomeSubdirs = [
            ".ssh",
            ".gnupg",
            ".aws",
            ".kube",
            ".docker",
            ".netrc",
            "Library/Keychains"
        ]
        for sub in sensitiveHomeSubdirs {
            let forbidden = normalizePathString(homeDirectory.appendingPathComponent(sub).path)
            if isSameOrDescendant(candidatePath, of: forbidden) || isSameOrDescendant(forbidden, of: candidatePath) {
                throw RootPathValidationError.forbiddenSystemOrSensitivePath(candidatePath)
            }
        }

        // 4. Reject ~/.agentkit (and descendants) and ~/.skillx (and ancestors/descendants)
        let agentKitPath = normalizePathString(homeDirectory.appendingPathComponent(".agentkit").path)
        if isSameOrDescendant(candidatePath, of: agentKitPath) {
            throw RootPathValidationError.forbiddenSkillXOrAgentKitPath(candidatePath)
        }
        if isSameOrDescendant(candidatePath, of: skillxPath) || isSameOrDescendant(skillxPath, of: candidatePath) {
            throw RootPathValidationError.forbiddenSkillXOrAgentKitPath(candidatePath)
        }

        // 5. Enforce non-overlapping invariant with existing roots
        for existingRaw in existingRawPaths {
            let existing = Self.expandPath(existingRaw, homeDirectory: homeDirectory)
            let existingPath = normalizePathString(existing.path)
            if isSameOrDescendant(candidatePath, of: existingPath) || isSameOrDescendant(existingPath, of: candidatePath) {
                throw RootPathValidationError.overlappingRoot(candidate: candidatePath, existing: existingPath)
            }
        }

        return candidate
    }

    /// Validates a manually registered project workspace root (Red-Team S3 / A2).
    /// Blocks `/`, `~`, system dirs (`/Volumes` itself, while permitting project folders under `/Volumes/<ExternalDrive>/...`),
    /// credential dirs, global agent dirs (`~/.claude`, `~/.agents`, `~/.codex`, `~/.cursor`, `~/.gemini`, `~/.config/opencode`),
    /// `~/.skillx`, `~/.agentkit`, non-existent/non-directory paths, and exact duplicate canonical roots.
    public func validateProjectRoot(
        rawPath: String,
        againstExisting existingRawPaths: [String] = []
    ) throws -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RootPathValidationError.emptyPath
        }
        guard trimmed == "~" || trimmed.hasPrefix("~/") || trimmed.hasPrefix("/") else {
            throw RootPathValidationError.relativePathNotAllowed(trimmed)
        }

        let candidate = Self.expandPath(trimmed, homeDirectory: homeDirectory)
        let candidatePath = normalizePathString(candidate.path)
        let homePath = normalizePathString(homeDirectory.path)
        let skillxPath = normalizePathString(skillxRoot.path)

        // 1. Reject filesystem root, home root, and `/Volumes` root itself (permit `/Volumes/<vol>/<project>`)
        if candidatePath == "/" || candidatePath == homePath || candidatePath == "/Volumes" {
            throw RootPathValidationError.forbiddenSystemOrSensitivePath(candidatePath)
        }

        // 2. Reject system directories (exact or descendants)
        let forbiddenSystemPrefixes = [
            "/System",
            "/usr",
            "/bin",
            "/sbin",
            "/etc",
            "/private/etc",
            "/Library",
            "/Applications",
            "/dev",
            "/proc"
        ]
        for prefix in forbiddenSystemPrefixes {
            if isSameOrDescendant(candidatePath, of: prefix) {
                throw RootPathValidationError.forbiddenSystemOrSensitivePath(candidatePath)
            }
        }
        if candidatePath == "/var" || candidatePath == "/private/var" || candidatePath == "/private" {
            throw RootPathValidationError.forbiddenSystemOrSensitivePath(candidatePath)
        }

        // 3. Reject sensitive credential directories AND global agent root directories under home (Red-Team S3)
        let forbiddenHomeSubdirs = [
            ".ssh",
            ".gnupg",
            ".aws",
            ".kube",
            ".docker",
            ".netrc",
            "Library/Keychains",
            ".claude",
            ".agents",
            ".codex",
            ".cursor",
            ".gemini",
            ".config/opencode"
        ]
        for sub in forbiddenHomeSubdirs {
            let forbidden = normalizePathString(homeDirectory.appendingPathComponent(sub).path)
            if isSameOrDescendant(candidatePath, of: forbidden) || isSameOrDescendant(forbidden, of: candidatePath) {
                throw RootPathValidationError.forbiddenSystemOrSensitivePath(candidatePath)
            }
        }

        // 4. Reject ~/.agentkit and ~/.skillx
        let agentKitPath = normalizePathString(homeDirectory.appendingPathComponent(".agentkit").path)
        if isSameOrDescendant(candidatePath, of: agentKitPath) || isSameOrDescendant(agentKitPath, of: candidatePath) {
            throw RootPathValidationError.forbiddenSkillXOrAgentKitPath(candidatePath)
        }
        if isSameOrDescendant(candidatePath, of: skillxPath) || isSameOrDescendant(skillxPath, of: candidatePath) {
            throw RootPathValidationError.forbiddenSkillXOrAgentKitPath(candidatePath)
        }

        // 5. Ensure directory exists on disk
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue else {
            throw RootPathValidationError.notADirectory(candidatePath)
        }

        // 6. Reject exact duplicate canonical roots (while permitting nested monorepo packages — Red-Team A2)
        for existingRaw in existingRawPaths {
            let existing = Self.expandPath(existingRaw, homeDirectory: homeDirectory)
            let existingPath = normalizePathString(existing.path)
            if candidatePath == existingPath {
                throw RootPathValidationError.duplicateProjectRoot(candidatePath)
            }
        }

        return candidate
    }

    /// Validates a project-relative agent skills path such as `.claude/skills` or `.agents/skills` (Red-Team S3).
    /// Rejects empty strings, absolute paths, leading `-`, backslashes, `.`/`..`, null bytes, and case-insensitive `.git`.
    public static func validateProjectRelativeSkillsPath(_ rawRelativePath: String) throws -> String {
        let trimmed = rawRelativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RootPathValidationError.invalidRelativeSkillsPath(rawRelativePath)
        }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.hasPrefix("-") {
            throw RootPathValidationError.invalidRelativeSkillsPath(trimmed)
        }
        if trimmed.contains("\\") || trimmed.contains("\0") {
            throw RootPathValidationError.invalidRelativeSkillsPath(trimmed)
        }

        let rawComponents = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var cleaned: [String] = []
        for component in rawComponents {
            if component.isEmpty {
                // Allow trailing slash only, reject double slash
                if component == rawComponents.last && !cleaned.isEmpty {
                    continue
                }
                throw RootPathValidationError.invalidRelativeSkillsPath(trimmed)
            }
            if component == "." || component == ".." || component.hasPrefix("-") {
                throw RootPathValidationError.invalidRelativeSkillsPath(trimmed)
            }
            if component.lowercased() == ".git" {
                throw RootPathValidationError.invalidRelativeSkillsPath(trimmed)
            }
            cleaned.append(component)
        }

        guard !cleaned.isEmpty else {
            throw RootPathValidationError.invalidRelativeSkillsPath(trimmed)
        }
        return cleaned.joined(separator: "/")
    }

    private func normalizePathString(_ path: String) -> String {
        guard path.count > 1, path.hasSuffix("/") else { return path }
        return String(path.dropLast())
    }

    private func isSameOrDescendant(_ path: String, of base: String) -> Bool {
        if path == base { return true }
        let prefix = base == "/" ? "/" : base + "/"
        return path.hasPrefix(prefix)
    }
}
