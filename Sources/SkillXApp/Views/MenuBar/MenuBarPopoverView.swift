import SwiftUI
import AppKit
import SkillXCore

/// Lightweight 300pt macOS MenuBarExtra companion popover (Red-Team F10/F13).
struct MenuBarPopoverView: View {
    @Bindable var store: AppStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack {
                Image(systemName: "square.stack.3d.up")
                    .foregroundStyle(Color.accentColor)
                Text("SkillX")
                    .font(.system(size: 13.5, weight: .semibold))
                Text(store.activeScope.displayName)
                    .font(.system(size: 10.5, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(
                        (store.activeScope.isProject ? DesignTokens.projectScope : DesignTokens.accentPrimary).opacity(0.15),
                        in: RoundedRectangle(cornerRadius: 4)
                    )
                    .foregroundStyle(store.activeScope.isProject ? DesignTokens.projectScopeText : DesignTokens.accentPrimary)
                    .lineLimit(1)
                Spacer()
                HStack(spacing: 5) {
                    Circle()
                        .fill(store.isWatcherLive ? DesignTokens.statusSynced : DesignTokens.statusDrifted)
                        .frame(width: 7, height: 7)
                    Text(store.isWatcherLive ? "Live" : "Idle")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            if store.isLockfileGuardTripped {
                HStack(spacing: 6) {
                    Image(systemName: "xmark.octagon.fill")
                        .foregroundStyle(DesignTokens.statusError)
                    Text("Lockfile unreadable — mutations paused")
                        .font(.system(size: 11, weight: .medium))
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DesignTokens.statusError.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
            }

            Divider()

            // Active Profile Radio Switcher
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("GLOBAL PROFILES")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(0.5)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(store.globalSkillXCount) SX + \(store.globalAgentKitCount) ak")
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }

                ForEach(store.profilesFile.profiles) { profile in
                    let isActive = profile.id == store.profilesFile.activeProfileId
                    Button {
                        if !isActive {
                            store.switchProfile(profile)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: isActive ? "largecircle.fill.circle" : "circle")
                                .font(.system(size: 12))
                                .foregroundStyle(isActive ? Color.accentColor : .secondary)
                            Text(profile.name)
                                .font(.system(size: 12.5, weight: isActive ? .medium : .regular))
                            Spacer()
                            Text("\(profile.uniqueSkillCount)")
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isMutationModalOpen || store.isGlobalLockfileGuardTripped)
                }
            }

            Divider()

            // Agent Quick Pulse
            VStack(alignment: .leading, spacing: 5) {
                Text("AGENT QUICK PULSE")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(.secondary)

                if store.activeScope.isProject {
                    ForEach(store.effectiveProjectTokenBreakdowns.prefix(5)) { b in
                        HStack(spacing: 6) {
                            AgentIconView(agentId: b.agentId, size: 13)
                            Text(b.agentDisplayName)
                                .font(.system(size: 12))
                                .lineLimit(1)
                            Spacer()
                            Text("\(b.totalActiveCount) · ~\(b.totalTokens.formatted())t")
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(b.totalTokens > TokenEstimator.softBudgetLimit ? DesignTokens.statusDrifted : .secondary)
                        }
                    }
                } else {
                    ForEach(store.agentTokenBreakdowns.prefix(5)) { b in
                        HStack(spacing: 6) {
                            AgentIconView(agentId: b.agentId, size: 13)
                            Text(b.agentDisplayName)
                                .font(.system(size: 12))
                                .lineLimit(1)
                            Spacer()
                            Text("\(b.activeCount) · ~\(b.totalTokens.formatted())t")
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(b.totalTokens > TokenEstimator.softBudgetLimit ? DesignTokens.statusDrifted : .secondary)
                        }
                    }
                }
            }

            // Drifted Skills Alert Pill (only when > 0)
            if store.driftedCount > 0 {
                Button {
                    store.sidebarSelection = .drifted
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(DesignTokens.statusDrifted)
                        Text("\(store.driftedCount) drifted skill(s) need review")
                            .font(.system(size: 11.5, weight: .medium))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(DesignTokens.statusDrifted.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
            }

            Divider()

            // Footer Actions
            HStack {
                Button("Open SkillX") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("Rescan") {
                    store.rescan(forceRefreshGlobalSnapshot: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 300)
        .onAppear {
            store.startIfNeeded()
        }
    }
}
