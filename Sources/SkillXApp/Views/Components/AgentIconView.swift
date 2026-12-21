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

    var body: some View {
        if Self.bundledIconIds.contains(agentId), let nsImage = Self.loadIcon(named: agentId) {
            if Self.templateAgentIds.contains(agentId) {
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

    private static func loadIcon(named name: String) -> NSImage? {
        // 1. Standalone SkillX.app/Contents/Resources/AgentIcons/<name>.png
        if let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "AgentIcons"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        // 2. SwiftPM resource bundle inside Contents/Resources or next to executable
        if let url = Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "AgentIcons"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        return nil
    }
}
