import SwiftUI
import AppKit

/// Renders authentic brand icons for built-in AI coding agents (Claude Code, Antigravity,
/// Gemini, Codex/OpenAI, OpenCode, Cursor, Agents Shared) with safe resource lookup across
/// `dist/SkillX.app`, `swift run`, and Xcode builds.
struct AgentIconView: View {
    let agentId: String
    var size: CGFloat = 15

    private static let templateAgentIds: Set<String> = ["codex", "opencode", "cursor"]
    private static let bundledIconIds: Set<String> = [
        "claude-code", "antigravity-cli", "gemini-config", "codex", "opencode", "cursor"
    ]
    @MainActor private static var iconCache: [String: NSImage] = [:]
    @MainActor private static var missingIconIds: Set<String> = []

    private var resolvedIconId: String {
        agentId == "gemini" ? "gemini-config" : agentId
    }

    var body: some View {
        if Self.bundledIconIds.contains(resolvedIconId), let nsImage = Self.loadIcon(named: resolvedIconId) {
            if Self.templateAgentIds.contains(resolvedIconId) {
                Image(nsImage: nsImage)
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: size, height: size)
                    .foregroundStyle(.primary.opacity(0.88))
            } else {
                Image(nsImage: nsImage)
                    .renderingMode(.original)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: size, height: size)
            }
        } else if agentId == "agents-shared" {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: size * 0.85, weight: .semibold))
                .foregroundStyle(DesignTokens.ownerAgentKit)
                .frame(width: size, height: size)
        } else {
            Image(systemName: "folder.fill")
                .font(.system(size: size * 0.82))
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
        }
    }

    @MainActor
    private static func loadIcon(named name: String) -> NSImage? {
        if let cached = iconCache[name] {
            return cached
        }
        if missingIconIds.contains(name) {
            return nil
        }
        // 1. Standalone SkillX.app/Contents/Resources/AgentIcons/<name>.png
        if let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "AgentIcons"),
           let img = NSImage(contentsOf: url) {
            iconCache[name] = img
            return img
        }
        // 2. SwiftPM resource bundle inside Contents/Resources or next to executable
        if let url = Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "AgentIcons"),
           let img = NSImage(contentsOf: url) {
            iconCache[name] = img
            return img
        }
        missingIconIds.insert(name)
        return nil
    }
}
