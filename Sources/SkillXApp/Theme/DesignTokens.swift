import SwiftUI
import AppKit
import SkillXCore

/// Adaptive Light/Dark semantic design tokens aligned 1:1 with `docs/ui-ux-prototype.html`
/// and `docs/ui-ux-design-spec.md`.
enum DesignTokens {
    // MARK: Surfaces (Deep Slate Dark / Crisp White Light)
    static let surfaceWindow = adaptiveColor(
        dark: NSColor(srgbRed: 0.086, green: 0.094, blue: 0.114, alpha: 1.0), // #16181D
        light: NSColor(srgbRed: 1.000, green: 1.000, blue: 1.000, alpha: 1.0) // #FFFFFF
    )
    static let surfaceSidebar = adaptiveColor(
        dark: NSColor(srgbRed: 0.102, green: 0.114, blue: 0.141, alpha: 1.0), // #1A1D24
        light: NSColor(srgbRed: 0.957, green: 0.961, blue: 0.973, alpha: 1.0) // #F4F5F8
    )
    static let surfaceList = adaptiveColor(
        dark: NSColor(srgbRed: 0.098, green: 0.110, blue: 0.137, alpha: 1.0), // #191C23
        light: NSColor(srgbRed: 0.980, green: 0.980, blue: 0.980, alpha: 1.0) // #FAFAFA
    )
    static let surfaceCard = adaptiveColor(
        dark: NSColor(srgbRed: 0.118, green: 0.133, blue: 0.169, alpha: 1.0), // #1E222B
        light: NSColor(srgbRed: 0.973, green: 0.980, blue: 0.988, alpha: 1.0) // #F8FAFC
    )
    static let surfaceElevated = adaptiveColor(
        dark: NSColor(srgbRed: 0.145, green: 0.165, blue: 0.212, alpha: 1.0), // #252A36
        light: NSColor(srgbRed: 1.000, green: 1.000, blue: 1.000, alpha: 1.0) // #FFFFFF
    )
    static let surfaceInput = adaptiveColor(
        dark: NSColor(white: 1.0, alpha: 0.06),
        light: NSColor(srgbRed: 0.059, green: 0.090, blue: 0.165, alpha: 0.055)
    )
    static let surfaceHover = adaptiveColor(
        dark: NSColor(white: 1.0, alpha: 0.055),
        light: NSColor(srgbRed: 0.059, green: 0.090, blue: 0.165, alpha: 0.045)
    )
    static let selectedBg = adaptiveColor(
        dark: NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 0.22),
        light: NSColor(srgbRed: 0.145, green: 0.388, blue: 0.922, alpha: 0.12)
    )
    static let selectedBorder = adaptiveColor(
        dark: NSColor(srgbRed: 0.376, green: 0.647, blue: 0.980, alpha: 0.45),
        light: NSColor(srgbRed: 0.145, green: 0.388, blue: 0.922, alpha: 0.35)
    )
    static let borderSubtle = adaptiveColor(
        dark: NSColor(white: 1.0, alpha: 0.085),
        light: NSColor(srgbRed: 0.059, green: 0.090, blue: 0.165, alpha: 0.09)
    )
    static let borderStrong = adaptiveColor(
        dark: NSColor(white: 1.0, alpha: 0.16),
        light: NSColor(srgbRed: 0.059, green: 0.090, blue: 0.165, alpha: 0.16)
    )

    // MARK: Semantic Status
    static let accentPrimary = adaptiveColor(
        dark: NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 1.0), // #3B82F6
        light: NSColor(srgbRed: 0.145, green: 0.388, blue: 0.922, alpha: 1.0) // #2563EB
    )
    static let statusSynced = adaptiveColor(
        dark: NSColor(srgbRed: 0.133, green: 0.773, blue: 0.369, alpha: 1.0), // #22C55E
        light: NSColor(srgbRed: 0.086, green: 0.639, blue: 0.290, alpha: 1.0) // #16A34A
    )
    static let statusSyncedText = adaptiveColor(
        dark: NSColor(srgbRed: 0.290, green: 0.871, blue: 0.502, alpha: 1.0), // #4ADE80
        light: NSColor(srgbRed: 0.082, green: 0.502, blue: 0.239, alpha: 1.0) // #15803D
    )
    static let statusDrifted = adaptiveColor(
        dark: NSColor(srgbRed: 0.961, green: 0.620, blue: 0.043, alpha: 1.0), // #F59E0B
        light: NSColor(srgbRed: 0.851, green: 0.467, blue: 0.024, alpha: 1.0) // #D97706
    )
    static let statusDriftedText = adaptiveColor(
        dark: NSColor(srgbRed: 0.984, green: 0.749, blue: 0.141, alpha: 1.0), // #FBBF24
        light: NSColor(srgbRed: 0.706, green: 0.325, blue: 0.035, alpha: 1.0) // #B45309
    )
    static let statusError = adaptiveColor(
        dark: NSColor(srgbRed: 0.937, green: 0.267, blue: 0.267, alpha: 1.0), // #EF4444
        light: NSColor(srgbRed: 0.863, green: 0.149, blue: 0.149, alpha: 1.0) // #DC2626
    )
    static let statusErrorText = adaptiveColor(
        dark: NSColor(srgbRed: 0.973, green: 0.443, blue: 0.443, alpha: 1.0), // #F87171
        light: NSColor(srgbRed: 0.725, green: 0.110, blue: 0.110, alpha: 1.0) // #B91C1C
    )

    // MARK: Ownership Colors
    static let ownerAgentKit = adaptiveColor(
        dark: NSColor(srgbRed: 0.506, green: 0.549, blue: 0.973, alpha: 1.0), // #818CF8
        light: NSColor(srgbRed: 0.310, green: 0.275, blue: 0.898, alpha: 1.0) // #4F46E5
    )
    static let ownerExternal = adaptiveColor(
        dark: NSColor(srgbRed: 0.796, green: 0.835, blue: 0.882, alpha: 1.0), // #CBD5E1
        light: NSColor(srgbRed: 0.278, green: 0.333, blue: 0.412, alpha: 1.0) // #475569
    )
    static let ownerSkillX = statusSyncedText
    static let ownerUnmanaged = adaptiveColor(
        dark: NSColor(srgbRed: 0.612, green: 0.639, blue: 0.686, alpha: 1.0), // #9CA3AF (subtle neutral, not warning yellow)
        light: NSColor(srgbRed: 0.278, green: 0.333, blue: 0.412, alpha: 1.0) // #475569
    )
    /// Amber accent reserved for Context Budget's "Unmanaged" bar segment
    static let budgetUnmanagedBar = statusDrifted

    // MARK: Project Scope & Git Semantics
    static let projectScope = adaptiveColor(
        dark: NSColor(srgbRed: 0.024, green: 0.714, blue: 0.831, alpha: 1.0), // #06B6D4
        light: NSColor(srgbRed: 0.031, green: 0.569, blue: 0.698, alpha: 1.0) // #0891B2
    )
    static let projectScopeText = adaptiveColor(
        dark: NSColor(srgbRed: 0.133, green: 0.827, blue: 0.933, alpha: 1.0), // #22D3EE
        light: NSColor(srgbRed: 0.055, green: 0.455, blue: 0.565, alpha: 1.0) // #0E7490
    )
    static let gitTracked = adaptiveColor(
        dark: NSColor(srgbRed: 0.655, green: 0.545, blue: 0.980, alpha: 1.0), // #A78BFA
        light: NSColor(srgbRed: 0.486, green: 0.227, blue: 0.929, alpha: 1.0) // #7C3AED
    )

    // MARK: Diff Highlights
    static let diffAddBg = adaptiveColor(
        dark: NSColor(srgbRed: 0.133, green: 0.773, blue: 0.369, alpha: 0.14),
        light: NSColor(srgbRed: 0.086, green: 0.639, blue: 0.290, alpha: 0.11)
    )
    static let diffDelBg = adaptiveColor(
        dark: NSColor(srgbRed: 0.937, green: 0.267, blue: 0.267, alpha: 0.16),
        light: NSColor(srgbRed: 0.863, green: 0.149, blue: 0.149, alpha: 0.10)
    )

    static func ownershipColor(for tier: OwnershipTier) -> Color {
        switch tier {
        case .externalAgentKit: return ownerAgentKit
        case .externalSkillsCLI, .externalPlugin, .externalBuiltin, .externalDependentSymlink:
            return ownerExternal
        case .skillXLibrary: return ownerSkillX
        case .unmanagedLocal: return ownerUnmanaged
        }
    }

    static func ownershipSymbol(for tier: OwnershipTier) -> String {
        switch tier {
        case .externalAgentKit: return "lock.fill"
        case .externalSkillsCLI, .externalPlugin, .externalBuiltin, .externalDependentSymlink:
            return "lock.shield.fill"
        case .skillXLibrary: return "checkmark.seal.fill"
        case .unmanagedLocal: return "folder"
        }
    }

    private static func adaptiveColor(dark: NSColor, light: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.darkAqua, .aqua])
            return match == .darkAqua ? dark : light
        })
    }

    // MARK: Formatters

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static let enUSLocale = Locale(identifier: "en_US")

    static func formatTokens(_ count: Int) -> String {
        count.formatted(.number.locale(enUSLocale))
    }

    static func bumpPatchVersion(_ current: String?) -> String {
        guard let current, !current.isEmpty else { return "1.0.0" }
        let cleaned = current.hasPrefix("v") ? String(current.dropFirst()) : current
        let parts = cleaned.split(separator: ".")
        if parts.count == 3,
           let major = Int(parts[0]),
           let minor = Int(parts[1]),
           let patch = Int(parts[2]) {
            return "\(major).\(minor).\(patch + 1)"
        }
        return "1.0.1"
    }

    static func shortenHomePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
