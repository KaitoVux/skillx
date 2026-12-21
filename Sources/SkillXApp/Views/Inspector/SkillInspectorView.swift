import SwiftUI
import SkillXCore

struct SkillInspectorView: View {
    @Bindable var store: AppStore
    let skill: SkillRecord

    var body: some View {
        VStack(spacing: 0) {
            if store.isLockfileGuardTripped {
                lockfileErrorBanner
            }

            VStack(alignment: .leading, spacing: 14) {
                headerRow

                if skill.isProtected {
                    ownershipGuardBanner
                } else if skill.isDrifted {
                    driftWarningBanner
                }

                // Compact left-aligned macOS segmented control matching prototype `.segmented`
                segmentedTabBar
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .padding(.bottom, 12)

            // Active Tab Content
            Group {
                switch effectiveInspectorTab {
                case .overview:
                    OverviewMountsTab(store: store, skill: skill)
                case .diff:
                    DiffSyncTab(store: store, skill: skill)
                case .files:
                    FilesTreeTab(store: store, skill: skill)
                case .history:
                    HistoryTab(store: store, skill: skill)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DesignTokens.surfaceWindow)
        .onChange(of: skill.id) { _, _ in
            if skill.ownership.skipsDriftTracking && store.selectedInspectorTab == .diff {
                store.selectedInspectorTab = .overview
            }
        }
        .onAppear {
            if skill.ownership.skipsDriftTracking && store.selectedInspectorTab == .diff {
                store.selectedInspectorTab = .overview
            }
        }
    }

    private var visibleTabs: [InspectorTab] {
        if skill.ownership.skipsDriftTracking {
            return InspectorTab.allCases.filter { $0 != .diff }
        }
        return InspectorTab.allCases
    }

    private var effectiveInspectorTab: InspectorTab {
        if skill.ownership.skipsDriftTracking && store.selectedInspectorTab == .diff {
            return .overview
        }
        return store.selectedInspectorTab
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 9) {
                    Text(skill.name.rawValue)
                        .font(.system(size: 20, weight: .semibold))
                        .tracking(-0.3)

                    OwnershipBadge(tier: skill.ownership)

                    if let version = skill.version {
                        Text("v\(version)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 5))
                            .overlay(RoundedRectangle(cornerRadius: 5).stroke(DesignTokens.borderSubtle, lineWidth: 1))
                            .foregroundStyle(.secondary)
                    }
                }

                if !skill.description.isEmpty {
                    Text(skill.description)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: 640, alignment: .leading)
                }
            }

            Spacer(minLength: 12)

            // Labeled crisp action buttons matching prototype `.header-actions`
            HStack(spacing: 8) {
                if let sourceURL = skill.primarySourceURL {
                    Button {
                        store.revealInFinder(url: sourceURL)
                    } label: {
                        Label("Reveal", systemImage: "folder")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 10)
                            .frame(height: 29)
                            .background(DesignTokens.surfaceElevated, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(DesignTokens.borderStrong, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Reveal in Finder (⇧⌘R)")

                    Button {
                        store.openInEditor(url: sourceURL.appendingPathComponent("SKILL.md"))
                    } label: {
                        Label("Edit", systemImage: "square.and.pencil")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 10)
                            .frame(height: 29)
                            .background(DesignTokens.surfaceElevated, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(DesignTokens.borderStrong, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help("Open SKILL.md in Editor (⌘E)")
                }

                if !skill.isProtected {
                    if skill.ownership.isUnmanagedLocal {
                        Button {
                            store.requestMoveToLibrary(skill: skill)
                        } label: {
                            Label("Move to Library…", systemImage: "tray.and.arrow.down")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .frame(height: 29)
                                .background(DesignTokens.accentPrimary, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isLockfileGuardTripped)
                    } else if skill.ownership.isSkillXManaged {
                        Button {
                            store.requestDetach(skill: skill)
                        } label: {
                            Label("Detach…", systemImage: "arrow.uturn.backward.square")
                                .font(.system(size: 12, weight: .medium))
                                .padding(.horizontal, 10)
                                .frame(height: 29)
                                .background(DesignTokens.surfaceElevated, in: RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(DesignTokens.borderStrong, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isLockfileGuardTripped)
                    }

                    Button {
                        store.requestSafeDelete(skill: skill)
                    } label: {
                        Label("Delete…", systemImage: "trash")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(DesignTokens.statusErrorText)
                            .padding(.horizontal, 10)
                            .frame(height: 29)
                            .background(DesignTokens.statusError.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(DesignTokens.statusError.opacity(0.35), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isLockfileGuardTripped)
                }
            }
        }
    }

    // MARK: - Accessible High-Contrast Segmented Tab Bar

    private var segmentedTabBar: some View {
        HStack(spacing: 4) {
            ForEach(visibleTabs) { tab in
                InspectorTabButton(
                    tab: tab,
                    isSelected: effectiveInspectorTab == tab,
                    driftBadgeCount: (tab == .diff && skill.isDrifted) ? max(1, skill.differingSiblingFiles.count) : nil
                ) {
                    store.selectedInspectorTab = tab
                }
            }
        }
        .padding(4)
        .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(DesignTokens.borderStrong, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Inspector Tabs")
    }

    // MARK: - Banners (Two-line bold title + secondary subtitle matching prototype)

    private var ownershipGuardBanner: some View {
        let color = DesignTokens.ownershipColor(for: skill.ownership)
        let (headline, detail): (String, String) = {
            switch skill.ownership {
            case .externalAgentKit(let identity, let kit):
                let kitInfo = kit.map { " (\($0))" } ?? ""
                return (
                    "Managed by AgentKit (\(identity)\(kitInfo))",
                    "Installed via copy projection. Read-only in SkillX to prevent conflicts with `ak upgrade`."
                )
            case .externalSkillsCLI(let source):
                return (
                    "Managed by Skills CLI (\(source))",
                    "Tracked in ~/.agents/.skill-lock.json. Read-only in SkillX to preserve external CLI ownership."
                )
            case .externalPlugin:
                return (
                    "Managed by External Plugin",
                    "Bundled inside an IDE/agent plugin directory. Read-only in SkillX."
                )
            case .externalBuiltin:
                return (
                    "System Built-in Skill",
                    "Shipped directly by the agent runtime (.system / builtin). Read-only in SkillX."
                )
            case .externalDependentSymlink(let by):
                return (
                    "Protected Symlink Target (linked by '\(by)')",
                    "Read-only in SkillX so external symlinks never break."
                )
            case .skillXLibrary, .unmanagedLocal:
                return ("", "")
            }
        }()

        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: DesignTokens.ownershipSymbol(for: skill.ownership))
                .foregroundStyle(color)
                .font(.system(size: 13.5))
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(color.opacity(0.30), lineWidth: 1)
        )
    }

    private var driftWarningBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DesignTokens.statusDrifted)
                .font(.system(size: 14))
            VStack(alignment: .leading, spacing: 2) {
                Text("Content diverged across \(skill.agentInstances.count) directories")
                    .font(.system(size: 12, weight: .semibold))
                Text("\(skill.differingSiblingFiles.count) file(s) differ. Compare side-by-side and consolidate into ~/.skillx/library/.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Inspect Diff") {
                store.selectedInspectorTab = .diff
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("Move to Library…") {
                store.requestMoveToLibrary(skill: skill)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(store.isLockfileGuardTripped)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(DesignTokens.statusDrifted.opacity(0.13), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(DesignTokens.statusDrifted.opacity(0.32), lineWidth: 1)
        )
    }

    private var lockfileErrorBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "xmark.octagon.fill")
                .foregroundStyle(DesignTokens.statusError)
            VStack(alignment: .leading, spacing: 2) {
                Text("Safety Lock Active — External Lockfile Unreadable")
                    .font(.system(size: 12, weight: .semibold))
                if let first = store.lockfileErrors.first {
                    Text(first.message)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Rescan") {
                store.rescan()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(DesignTokens.statusError.opacity(0.15))
    }
}

private struct InspectorTabButton: View {
    let tab: InspectorTab
    let isSelected: Bool
    let driftBadgeCount: Int?
    let action: () -> Void

    @State private var isHovered: Bool = false

    private var symbolName: String {
        switch tab {
        case .overview: return "square.grid.2x2"
        case .diff: return "arrow.left.arrow.right"
        case .files: return "folder"
        case .history: return "clock.arrow.circlepath"
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbolName)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                Text(tab.rawValue)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                if let driftBadgeCount {
                    Text("\(driftBadgeCount)")
                        .font(.system(size: 10, weight: .bold))
                        .monospacedDigit()
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1)
                        .background(
                            isSelected ? Color.white.opacity(0.24) : DesignTokens.statusDrifted.opacity(0.22),
                            in: Capsule()
                        )
                        .foregroundStyle(isSelected ? .white : DesignTokens.statusDriftedText)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 30)
            .background(
                isSelected
                    ? DesignTokens.accentPrimary
                    : (isHovered ? DesignTokens.surfaceHover : Color.clear),
                in: RoundedRectangle(cornerRadius: 6.5)
            )
            .foregroundStyle(isSelected ? .white : (isHovered ? .primary : .secondary))
            .contentShape(RoundedRectangle(cornerRadius: 6.5))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityLabel(tab.rawValue)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }
}
