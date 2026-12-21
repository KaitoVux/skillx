import SwiftUI
import SkillXCore

struct SidebarView: View {
    @Bindable var store: AppStore

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    navGroup("LIBRARY") {
                        navButton(
                            title: "All Skills",
                            symbol: "square.stack.3d.up",
                            count: store.totalSkillCount,
                            badgeStyle: .neutral,
                            section: .allSkills
                        )
                        navButton(
                            title: "SkillX Library",
                            symbol: "checkmark.seal",
                            symbolColor: DesignTokens.statusSynced,
                            count: store.skillXCount,
                            badgeStyle: store.skillXCount > 0 ? .green : .neutral,
                            section: .skillXLibrary
                        )
                        navButton(
                            title: "Unmanaged Local",
                            symbol: "folder",
                            count: store.unmanagedCount,
                            badgeStyle: .neutral,
                            section: .unmanagedLocal
                        )
                        navButton(
                            title: "Drifted",
                            symbol: "exclamationmark.triangle",
                            symbolColor: store.driftedCount > 0 ? DesignTokens.statusDrifted : .secondary,
                            count: store.driftedCount,
                            badgeStyle: store.driftedCount > 0 ? .amber : .neutral,
                            section: .drifted
                        )
                        navButton(
                            title: "Health Issues",
                            symbol: "heart.text.square",
                            symbolColor: store.healthIssuesCount > 0 ? DesignTokens.statusError : .secondary,
                            count: store.healthIssuesCount,
                            badgeStyle: store.healthIssuesCount > 0 ? .red : .neutral,
                            section: .healthIssues
                        )
                    }

                    navGroup("EXTERNAL (READ-ONLY)") {
                        navButton(
                            title: "AgentKit (ak)",
                            symbol: "lock.fill",
                            symbolColor: DesignTokens.ownerAgentKit,
                            count: store.agentKitCount,
                            badgeStyle: .indigo,
                            section: .externalAgentKit
                        )
                        navButton(
                            title: "Skills CLI & Plugins",
                            symbol: "lock.shield",
                            symbolColor: DesignTokens.ownerExternal,
                            count: store.otherExternalCount,
                            badgeStyle: .neutral,
                            section: .externalOther
                        )
                    }

                    navGroup("AGENTS") {
                        ForEach(store.settings.targets.filter(\.isEnabled)) { target in
                            agentNavButton(target: target)
                        }
                    }

                    navGroup("PROFILES") {
                        ForEach(store.profilesFile.profiles) { profile in
                            let isActive = profile.id == store.profilesFile.activeProfileId
                            SidebarHoverRow(
                                isSelected: isActive,
                                useSubtleSelection: true,
                                isDisabled: store.isMutationModalOpen
                            ) {
                                if !isActive {
                                    store.switchProfile(profile)
                                }
                            } content: {
                                HStack(spacing: 8) {
                                    Image(systemName: isActive ? "largecircle.fill.circle" : "circle")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(isActive ? DesignTokens.accentPrimary : .secondary)
                                        .frame(width: 15)
                                    Text(profile.name)
                                        .font(.system(size: 12.5, weight: isActive ? .semibold : .medium))
                                        .foregroundStyle(isActive ? .primary : .secondary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    countPill(profile.uniqueSkillCount, style: .neutral)
                                }
                            }
                            .contextMenu {
                                Button("Activate Profile") {
                                    store.switchProfile(profile)
                                }
                                .disabled(isActive || store.isMutationModalOpen)

                                Button("Rename…") {
                                    store.editingProfile = profile
                                    store.isProfileEditorPresented = true
                                }

                                if store.profilesFile.profiles.count > 1 {
                                    Divider()
                                    Button("Delete Profile", role: .destructive) {
                                        store.deleteProfile(profile)
                                    }
                                }
                            }
                        }

                        SidebarHoverRow(isSelected: false) {
                            store.editingProfile = nil
                            store.isProfileEditorPresented = true
                        } content: {
                            HStack(spacing: 8) {
                                Image(systemName: "plus.circle")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 15)
                                Text("New Profile…")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                        }
                    }

                    navGroup("TOOLS") {
                        navButton(
                            title: "Context Budget",
                            symbol: "gauge.with.dots.needle.50percent",
                            count: nil,
                            badgeStyle: .neutral,
                            section: .contextBudget
                        )
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 10)
            }

            Divider()
                .overlay(DesignTokens.borderSubtle)

            // Footer: FSEvents live indicator + scan time
            HStack(spacing: 6) {
                Circle()
                    .fill(store.isWatcherLive ? DesignTokens.statusSynced : DesignTokens.statusDrifted)
                    .frame(width: 6.5, height: 6.5)
                Text(store.isWatcherLive ? "FSEvents Live" : "Watcher Idle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if let scanned = store.lastScannedAt {
                    Text(scanned, style: .time)
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .background(DesignTokens.surfaceSidebar)
        .navigationSplitViewColumnWidth(min: 204, ideal: 228, max: 260)
    }

    private enum BadgeStyle {
        case neutral, green, amber, red, indigo
    }

    private func navGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 10)
                .padding(.bottom, 3)
            content()
        }
    }

    private func agentNavButton(target: AgentTarget) -> some View {
        let section = SidebarSection.agent(target.id)
        let isSelected = store.sidebarSelection == section
        return SidebarHoverRow(isSelected: isSelected) {
            store.sidebarSelection = section
        } content: {
            HStack(spacing: 8) {
                AgentIconView(agentId: target.id, size: 15)
                Text(target.displayName)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                countPill(store.skillCount(forAgentId: target.id), style: .neutral)
            }
        }
    }

    private func navButton(
        title: String,
        symbol: String,
        symbolColor: Color = .secondary,
        count: Int?,
        badgeStyle: BadgeStyle,
        section: SidebarSection
    ) -> some View {
        let isSelected = store.sidebarSelection == section
        return SidebarHoverRow(isSelected: isSelected) {
            store.sidebarSelection = section
        } content: {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .foregroundStyle(isSelected ? .primary : symbolColor)
                    .frame(width: 15)
                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let count {
                    countPill(count, style: badgeStyle)
                }
            }
        }
    }

    @ViewBuilder
    private func countPill(_ count: Int, style: BadgeStyle) -> some View {
        let (bg, fg): (Color, Color) = {
            switch style {
            case .neutral: return (DesignTokens.surfaceHover, .secondary)
            case .green: return (DesignTokens.statusSynced.opacity(0.14), DesignTokens.statusSyncedText)
            case .amber: return (DesignTokens.statusDrifted.opacity(0.15), DesignTokens.statusDriftedText)
            case .red: return (DesignTokens.statusError.opacity(0.16), DesignTokens.statusErrorText)
            case .indigo: return (DesignTokens.ownerAgentKit.opacity(0.15), DesignTokens.ownerAgentKit)
            }
        }()

        Text("\(count)")
            .font(.system(size: 11, weight: .semibold))
            .monospacedDigit()
            .padding(.horizontal, 6.5)
            .padding(.vertical, 1.5)
            .background(bg, in: Capsule())
            .foregroundStyle(fg)
    }
}

private struct SidebarHoverRow<Content: View>: View {
    let isSelected: Bool
    var useSubtleSelection: Bool = false
    var isDisabled: Bool = false
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var isHovered: Bool = false

    private var fillColor: Color {
        if isSelected {
            return useSubtleSelection ? DesignTokens.surfaceElevated : DesignTokens.selectedBg
        }
        return isHovered ? DesignTokens.surfaceHover : Color.clear
    }

    private var borderColor: Color {
        if isSelected {
            return useSubtleSelection ? DesignTokens.borderSubtle : DesignTokens.selectedBorder.opacity(0.65)
        }
        return Color.clear
    }

    var body: some View {
        Button(action: action) {
            content()
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(fillColor, in: RoundedRectangle(cornerRadius: 7))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(borderColor, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }
}
