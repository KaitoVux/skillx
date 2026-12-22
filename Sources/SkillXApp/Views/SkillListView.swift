import SwiftUI
import SkillXCore

struct SkillListView: View {
    @Bindable var store: AppStore
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Search box
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.tertiary)
                    .font(.system(size: 12))
                TextField("Search skills…", text: $store.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($isSearchFocused)
                if !store.searchText.isEmpty {
                    Button {
                        store.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                } else {
                    Text("⌘F")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1.5)
                        .background(DesignTokens.surfaceHover, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(DesignTokens.borderSubtle, lineWidth: 1))
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 29)
            .background(DesignTokens.surfaceInput, in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isSearchFocused ? DesignTokens.accentPrimary : DesignTokens.borderSubtle, lineWidth: 1)
            )
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 8)

            // Compact filter chips with full hit area & high-contrast active state (hidden in Available Library view)
            if store.sidebarSelection != .availableInLibrary {
                HStack(spacing: 5) {
                    ForEach(ListFilterChip.allCases) { chip in
                        let isSelected = store.listFilterChip == chip
                        Button {
                            store.listFilterChip = chip
                        } label: {
                            Text(chip.rawValue)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                                .padding(.horizontal, 10)
                                .frame(minHeight: 26)
                                .background(
                                    isSelected ? DesignTokens.accentPrimary : DesignTokens.surfaceInput,
                                    in: RoundedRectangle(cornerRadius: 6)
                                )
                                .foregroundStyle(isSelected ? .white : .secondary)
                                .contentShape(RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
                    }
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }

            Divider()
                .overlay(DesignTokens.borderSubtle)

            let items = store.filteredSkills
            if items.isEmpty {
                ContentUnavailableView(
                    store.isScanning ? "Scanning skills…" : "No Matching Skills",
                    systemImage: store.isScanning ? "arrow.trianglehead.2.clockwise" : "magnifyingglass",
                    description: Text(store.searchText.isEmpty ? "No skills in this filter." : "Try clearing the search query or filter chip.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            let hasInheritedGlobal = store.activeScope.isProject && items.contains(where: { store.isInheritedFromGlobal($0) })
                            if hasInheritedGlobal {
                                let projectItems = items.filter { !store.isInheritedFromGlobal($0) }
                                let globalItems = items.filter { store.isInheritedFromGlobal($0) }

                                if !projectItems.isEmpty {
                                    sectionHeader(
                                        title: "IN PROJECT",
                                        count: projectItems.count,
                                        dotColor: DesignTokens.projectScope
                                    )
                                    ForEach(projectItems) { skill in
                                        skillListRow(skill)
                                    }
                                }

                                if !globalItems.isEmpty {
                                    sectionHeader(
                                        title: "INHERITED FROM GLOBAL",
                                        count: globalItems.count,
                                        symbol: "globe"
                                    )
                                    .padding(.top, projectItems.isEmpty ? 0 : 8)
                                    ForEach(globalItems) { skill in
                                        skillListRow(skill)
                                    }
                                }
                            } else {
                                ForEach(items) { skill in
                                    skillListRow(skill)
                                }
                            }
                        }
                        .padding(6)
                    }
                    .focusable()
                    .focusEffectDisabled()
                    .onKeyPress(.downArrow) {
                        moveSelection(by: 1, in: items, proxy: proxy)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        moveSelection(by: -1, in: items, proxy: proxy)
                        return .handled
                    }
                }
            }

            Divider()
                .overlay(DesignTokens.borderSubtle)

            // List footer matching prototype `.list-footer`
            HStack {
                if store.sidebarSelection == .availableInLibrary {
                    Text("\(items.count) library skill(s) available to mount")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                } else if store.activeScope.isProject && (store.sidebarSelection == .allSkills || store.sidebarSelection == .contextBudget) {
                    let projInList = items.filter { !store.isInheritedFromGlobal($0) }.count
                    let globInList = items.count - projInList
                    Text("\(items.count) active (\(projInList) project · \(globInList) global)")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                } else if case .agent(let agentId) = store.sidebarSelection {
                    if store.activeScope.isProject {
                        let projInList = items.filter { !store.isInheritedFromGlobal($0) }.count
                        let globInList = items.count - projInList
                        Text("\(items.count) active (\(projInList) project · \(globInList) global)")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    } else {
                        let inherited = store.inheritedSkillCount(forAgentId: agentId)
                        if inherited > 0 {
                            Text("\(items.count) skills (\(inherited) via .agents)")
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                        } else {
                            Text("\(items.count) of \(store.totalSkillCount) skills")
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                        }
                    }
                } else {
                    Text("\(items.count) of \(store.totalSkillCount) skills")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                if store.driftedCount > 0 {
                    Text("\(store.driftedCount) drifted")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(DesignTokens.statusDriftedText)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .background(DesignTokens.surfaceList)
        .navigationSplitViewColumnWidth(min: 270, ideal: 306, max: 360)
        .onChange(of: store.searchFieldFocusTrigger) { _, _ in
            isSearchFocused = true
        }
    }

    @ViewBuilder
    private func skillListRow(_ skill: SkillRecord) -> some View {
        let isSelected = store.selectedSkillID == skill.id
        let isInheritedGlobal = store.isInheritedFromGlobal(skill)
        let isInheritedInView: Bool = {
            guard !isInheritedGlobal else { return false }
            if case .agent(let agentId) = store.sidebarSelection {
                return store.isSkillInheritedOnly(skill, forAgentId: agentId)
            }
            return false
        }()
        SkillRowView(
            skill: skill,
            isSelected: isSelected,
            isInheritedViaShared: isInheritedInView,
            isInheritedFromGlobal: isInheritedGlobal
        )
        .id(skill.id)
        .onTapGesture {
            store.selectedSkillID = skill.id
            if store.sidebarSelection == .contextBudget {
                store.sidebarSelection = .allSkills
            }
        }
    }

    private func sectionHeader(title: String, count: Int, dotColor: Color? = nil, symbol: String? = nil) -> some View {
        HStack(spacing: 5) {
            if let dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
            } else if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            Text("\(title) (\(count))")
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .padding(.bottom, 3)
    }

    private func moveSelection(by delta: Int, in items: [SkillRecord], proxy: ScrollViewProxy) {
        guard !items.isEmpty else { return }
        if let currentID = store.selectedSkillID,
           let idx = items.firstIndex(where: { $0.id == currentID }) {
            let nextIdx = max(0, min(items.count - 1, idx + delta))
            let nextID = items[nextIdx].id
            store.selectedSkillID = nextID
            proxy.scrollTo(nextID)
        } else if let firstID = items.first?.id {
            store.selectedSkillID = firstID
            proxy.scrollTo(firstID)
        }
    }
}

private struct SkillRowView: View {
    let skill: SkillRecord
    let isSelected: Bool
    var isInheritedViaShared: Bool = false
    var isInheritedFromGlobal: Bool = false
    @State private var isHovered: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // Line 1: 7pt Status Dot + Skill Name + Ownership Pill
            HStack(spacing: 7) {
                statusDot
                Text(skill.name.rawValue)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isInheritedFromGlobal ? .secondary : .primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if isInheritedFromGlobal {
                    Text("Global")
                        .font(.system(size: 9.5, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(DesignTokens.surfaceHover, in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(.tertiary)
                        .help("Inherited from Global Scope (~) — read-only in Project view")
                } else if skill.shadowsGlobalSkill && !skill.isAvailableFromLibraryOnly {
                    Text("Shadow")
                        .font(.system(size: 9.5, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(DesignTokens.statusDrifted.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(DesignTokens.statusDriftedText)
                        .help("Overrides Global skill of the same name in this project")
                }
                if isInheritedViaShared {
                    Text("shared")
                        .font(.system(size: 9.5, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(DesignTokens.surfaceHover, in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(.tertiary)
                        .help("Inherited from .agents/skills")
                }
                OwnershipBadge(tier: skill.ownership, isProjectScope: skill.isProjectScope, isAvailableOnly: skill.isAvailableFromLibraryOnly)
            }

            // Line 2: Indented description + agent count & tokens
            HStack(spacing: 8) {
                Text(skill.description.isEmpty ? "No description in SKILL.md" : skill.description)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                let mountedCount = skill.agentInstances.filter { $0.mountState.isMounted }.count
                Text(skill.isAvailableFromLibraryOnly
                     ? "Unmounted · ~\(skill.estimatedMetadataTokens)t"
                     : "\(mountedCount)a · ~\(skill.estimatedMetadataTokens)t")
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
            .padding(.leading, 14)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8.5)
        .background(
            isSelected
                ? DesignTokens.selectedBg
                : (isHovered ? DesignTokens.surfaceHover : Color.clear),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isSelected ? DesignTokens.selectedBorder : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onHover { hovering in isHovered = hovering }
        .accessibilityElement(children: .combine)
    }

    private var statusDot: some View {
        let color: Color = {
            if skill.hasErrors { return DesignTokens.statusError }
            if skill.isDrifted { return DesignTokens.statusDrifted }
            if skill.ownership.isSkillXManaged { return DesignTokens.statusSynced }
            if skill.ownership.isAgentKit { return DesignTokens.ownerAgentKit }
            return Color.secondary.opacity(0.6)
        }()
        return Circle()
            .fill(color)
            .frame(width: 7, height: 7)
    }
}

struct OwnershipBadge: View {
    let tier: OwnershipTier
    var isProjectScope: Bool = false
    var isAvailableOnly: Bool = false

    private var badgeText: String {
        if isAvailableOnly { return "Library" }
        if isProjectScope {
            switch tier {
            case .unmanagedLocal: return "Repo"
            case .skillXLibrary: return "SX Link"
            default: return tier.shortBadge
            }
        }
        return tier.shortBadge
    }

    var body: some View {
        let (bg, fg, border): (Color, Color, Color) = {
            switch tier {
            case .externalAgentKit:
                return (
                    DesignTokens.ownerAgentKit.opacity(0.14),
                    DesignTokens.ownerAgentKit,
                    DesignTokens.ownerAgentKit.opacity(0.32)
                )
            case .skillXLibrary:
                return (
                    DesignTokens.statusSynced.opacity(0.14),
                    DesignTokens.statusSyncedText,
                    Color.clear
                )
            case .externalSkillsCLI, .externalPlugin, .externalBuiltin, .externalDependentSymlink:
                return (
                    DesignTokens.ownerExternal.opacity(0.14),
                    DesignTokens.ownerExternal,
                    Color.clear
                )
            case .unmanagedLocal:
                if isProjectScope {
                    return (
                        DesignTokens.projectScope.opacity(0.15),
                        DesignTokens.projectScopeText,
                        DesignTokens.projectScope.opacity(0.30)
                    )
                }
                return (
                    DesignTokens.surfaceHover,
                    DesignTokens.ownerUnmanaged,
                    DesignTokens.borderSubtle
                )
            }
        }()

        HStack(spacing: 3) {
            if tier.isProtected {
                Image(systemName: "lock.fill")
                    .font(.system(size: 8))
            }
            Text(badgeText)
                .font(.system(size: 10, weight: .semibold))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(bg, in: RoundedRectangle(cornerRadius: 5))
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(border, lineWidth: 1)
        )
        .foregroundStyle(fg)
        .help(tier.displayLabel)
    }
}
