import Foundation

/// Detects plugin-bundled skills (`/plugins/`, `/builtin/skills/`) and Codex `.system/`
/// built-in skills (`.codex-system-skills.marker`) (Red-Team F9).
public struct PluginAndBuiltinDetector: OwnershipDetector, Sendable {
    public let id = "plugin-and-builtin"
    public let lockfileErrors: [LockfileError] = []

    public init() {}

    public func classify(_ context: OwnershipContext) -> DetectionResult {
        let pathsToInspect = [context.instancePath.path, context.resolvedPath?.path].compactMap { $0 }

        for path in pathsToInspect {
            if path.contains("/builtin/skills/") || path.contains("/.system/") {
                return .matched(.externalBuiltin)
            }
            if path.contains("/plugins/") {
                return .matched(.externalPlugin)
            }
        }

        // Check for Codex `.codex-system-skills.marker` inside parent dir or skill dir
        let fm = FileManager.default
        let parentMarker = context.instancePath.deletingLastPathComponent()
            .appendingPathComponent(".codex-system-skills.marker").path
        let selfMarker = context.instancePath
            .appendingPathComponent(".codex-system-skills.marker").path
        if fm.fileExists(atPath: parentMarker) || fm.fileExists(atPath: selfMarker) {
            return .matched(.externalBuiltin)
        }

        return .unmatched
    }
}

/// Detects skills stored in `~/.skillx/library/` or symlinked into `~/.skillx/library/`.
public struct SkillXLibraryDetector: OwnershipDetector, Sendable {
    public let id = "skillx-library"
    public let lockfileErrors: [LockfileError] = []
    private let canonicalLibraryPath: String

    public init(libraryDirectory: URL) {
        let canonical = RootPathValidator.canonicalize(libraryDirectory).path
        self.canonicalLibraryPath = canonical.hasSuffix("/") ? String(canonical.dropLast()) : canonical
    }

    public func classify(_ context: OwnershipContext) -> DetectionResult {
        let candidates = [context.resolvedPath, context.instancePath].compactMap { $0 }
        for url in candidates {
            let canonical = RootPathValidator.canonicalize(url).path
            if canonical == canonicalLibraryPath || canonical.hasPrefix(canonicalLibraryPath + "/") {
                return .matched(.skillXLibrary)
            }
        }
        return .unmatched
    }
}
