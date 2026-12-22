import SwiftUI
import SkillXCore

/// Context Budget & Health Dashboard with 4-segment stacked horizontal bars in Global scope
/// and Effective Total (`Global + Project`) stacked bars with per-agent shadowing deduplication in Project scope.
struct ContextBudgetView: View {
    @Bindable var store: AppStore

    private enum ProjectBudgetViewMode: String, CaseIterable, Identifiable {
        case effectiveTotal = "Effective Total"
        case projectOnly = "Project Only"
        case globalBase = "Global Base"
        var id: String { rawValue }
    }

    @State private var projectBudgetMode: ProjectBudgetViewMode = .effectiveTotal

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                kpiStrip
                if store.activeScope.isProject {
                    effectiveProjectBudgetCard
                } else {
                    perAgentBudgetCard
                }
                healthChecklistCard
            }
            .padding(24)
        }
        .background(DesignTokens.surfaceWindow)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Context Budget & Health")
                        .font(.system(size: 20, weight: .semibold))
                    if let ws = store.activeScope.projectWorkspace {
                        Text("\(ws.name) · Global + Project")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(DesignTokens.projectScope.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                            .foregroundStyle(DesignTokens.projectScopeText)
                    }
                }
                Text(store.activeScope.isProject
                     ? "Effective startup system-prompt metadata overhead per agent turn (Global + Project combined, deduplicating shadowed global skills and inherited .agents/skills)."
                     : "Estimated system-prompt metadata overhead per agent turn (name + description + framing) and actionable diagnostics.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if store.activeScope.isProject {
                Picker("View Mode", selection: $projectBudgetMode) {
                    ForEach(ProjectBudgetViewMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 310)
            }
        }
    }

    // MARK: - 4 KPI Cards

    private var kpiStrip: some View {
        HStack(spacing: 12) {
            if store.activeScope.isProject {
                let shadowedCount = store.skills.filter(\.shadowsGlobalSkill).count
                let maxEffective = store.effectiveProjectTokenBreakdowns.map(\.totalTokens).max() ?? 0
                kpiCard(
                    title: "Project Skills",
                    value: "\(store.totalSkillCount)",
                    symbol: "square.stack.3d.up",
                    tint: DesignTokens.projectScopeText
                )
                kpiCard(
                    title: "Peak Effective Load",
                    value: "~\(DesignTokens.formatTokens(maxEffective))t",
                    symbol: "gauge.with.dots.needle.50percent",
                    tint: maxEffective > TokenEstimator.softBudgetLimit ? DesignTokens.statusDrifted : .accentColor
                )
                kpiCard(
                    title: "Shadowed Global",
                    value: "\(shadowedCount)",
                    symbol: "square.2.layers.3d.top.filled",
                    tint: shadowedCount > 0 ? DesignTokens.statusDrifted : .secondary
                )
                kpiCard(
                    title: "Drifted / Issues",
                    value: "\(store.driftedCount) / \(store.healthIssuesCount)",
                    symbol: "exclamationmark.triangle.fill",
                    tint: (store.driftedCount + store.healthIssuesCount) > 0 ? DesignTokens.statusDrifted : DesignTokens.statusSynced
                )
            } else {
                kpiCard(
                    title: "Total Unique Skills",
                    value: "\(store.totalSkillCount)",
                    symbol: "square.stack.3d.up",
                    tint: .accentColor
                )
                kpiCard(
                    title: "External Protected",
                    value: "\(store.agentKitCount + store.otherExternalCount)",
                    symbol: "lock.fill",
                    tint: DesignTokens.ownerAgentKit
                )
                kpiCard(
                    title: "User Manageable",
                    value: "\(store.skillXCount + store.unmanagedCount)",
                    symbol: "checkmark.seal",
                    tint: DesignTokens.ownerSkillX
                )
                kpiCard(
                    title: "Drifted / Issues",
                    value: "\(store.driftedCount) / \(store.healthIssuesCount)",
                    symbol: "exclamationmark.triangle.fill",
                    tint: (store.driftedCount + store.healthIssuesCount) > 0 ? DesignTokens.statusDrifted : DesignTokens.statusSynced
                )
            }
        }
    }

    // MARK: - Effective Total (Global + Project) Stacked Bars

    private var effectiveProjectBudgetCard: some View {
        let displayedMax = store.effectiveProjectTokenBreakdowns.map { displayedTokens(for: $0) }.max() ?? TokenEstimator.softBudgetLimit
        let maxTokens = max(TokenEstimator.softBudgetLimit + 2000, displayedMax)

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("PER-AGENT METADATA TOKEN BUDGET (\(projectBudgetMode.rawValue.uppercased()))")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 12) {
                    legendItem("Global Base", DesignTokens.ownerAgentKit)
                    legendItem("Project Additions", DesignTokens.projectScope)
                    legendItem("15k Soft Limit", DesignTokens.statusDrifted)
                }
            }

            VStack(spacing: 14) {
                ForEach(store.effectiveProjectTokenBreakdowns) { breakdown in
                    effectiveAgentBarRow(breakdown, maxScale: maxTokens)
                }
            }
            .padding(16)
            .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(DesignTokens.borderSubtle, lineWidth: 1)
            )
        }
    }

    private func displayedTokens(for b: EffectiveAgentTokenBreakdown) -> Int {
        switch projectBudgetMode {
        case .effectiveTotal: return b.totalTokens
        case .projectOnly: return b.projectTokens
        case .globalBase: return b.globalTokens
        }
    }

    private func effectiveAgentBarRow(_ b: EffectiveAgentTokenBreakdown, maxScale: Int) -> some View {
        let shownTokens = displayedTokens(for: b)
        let shownCount: Int = {
            switch projectBudgetMode {
            case .effectiveTotal: return b.totalActiveCount
            case .projectOnly: return b.projectActiveCount
            case .globalBase: return b.globalActiveCount
            }
        }()
        let isOverSoftBudget = shownTokens > TokenEstimator.softBudgetLimit
        let globalPortion = (projectBudgetMode == .projectOnly) ? 0 : b.globalTokens
        let projectPortion = (projectBudgetMode == .globalBase) ? 0 : b.projectTokens

        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                HStack(spacing: 7) {
                    AgentIconView(agentId: b.agentId, size: 15)
                    Text(b.agentDisplayName)
                        .font(.system(size: 13, weight: .medium))
                    if b.inheritedCount > 0 {
                        let inheritedIds = store.activeScope.projectWorkspace?.agentTargets.first(where: { $0.id == b.agentId })?.inheritedRootIds ?? ["agents-shared"]
                        let inheritedLabel = (inheritedIds == ["agents-shared"])
                            ? "+\(b.inheritedCount) via .agents"
                            : "+\(b.inheritedCount) inherited"
                        Text(inheritedLabel)
                            .font(.system(size: 10.5, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(DesignTokens.surfaceElevated, in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.secondary)
                    }
                    if b.shadowedGlobalCount > 0 && projectBudgetMode == .effectiveTotal {
                        Text("-\(b.shadowedGlobalCount) shadowed")
                            .font(.system(size: 10.5, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(DesignTokens.statusDrifted.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(DesignTokens.statusDriftedText)
                    }
                }
                Spacer()
                Text("~\(DesignTokens.formatTokens(shownTokens)) tokens · \(shownCount) skills")
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(isOverSoftBudget ? DesignTokens.statusDriftedText : .secondary)
            }

            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                let scale = CGFloat(max(maxScale, 1))
                let gW = width * CGFloat(globalPortion) / scale
                let pW = width * CGFloat(projectPortion) / scale
                let markerX = width * CGFloat(TokenEstimator.softBudgetLimit) / scale

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(DesignTokens.borderSubtle)
                        .frame(height: 12)

                    HStack(spacing: 1) {
                        if gW > 0 { Rectangle().fill(DesignTokens.ownerAgentKit.opacity(0.85)).frame(width: gW) }
                        if pW > 0 { Rectangle().fill(DesignTokens.projectScope).frame(width: pW) }
                    }
                    .frame(height: 12)
                    .clipShape(RoundedRectangle(cornerRadius: 5))

                    Rectangle()
                        .fill(DesignTokens.statusDrifted.opacity(0.85))
                        .frame(width: 1.5, height: 18)
                        .offset(x: min(markerX, width - 2))
                        .help("Soft recommended metadata budget: 15,000 tokens")
                }
            }
            .frame(height: 18)

            HStack(spacing: 12) {
                Text("global: \(DesignTokens.formatTokens(b.globalTokens)) (\(b.globalActiveCount))")
                Text("project: +\(DesignTokens.formatTokens(b.projectTokens)) (\(b.projectActiveCount))")
                    .foregroundStyle(DesignTokens.projectScopeText)
                Text("ak: \(DesignTokens.formatTokens(b.agentKitTokens))")
                Text("SX: \(DesignTokens.formatTokens(b.skillXTokens))")
            }
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(.tertiary)
        }
    }

    private func kpiCard(title: String, value: String, symbol: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .font(.system(size: 22, weight: .semibold))
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(DesignTokens.borderSubtle, lineWidth: 1)
        )
    }

    // MARK: - 4-Segment Stacked Horizontal Token Bars

    private var perAgentBudgetCard: some View {
        let maxTokens = max(
            TokenEstimator.softBudgetLimit + 2000,
            store.agentTokenBreakdowns.map(\.totalTokens).max() ?? TokenEstimator.softBudgetLimit
        )

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("PER-AGENT METADATA TOKEN BUDGET")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                Spacer()
                legendRow
            }

            VStack(spacing: 14) {
                ForEach(store.agentTokenBreakdowns) { breakdown in
                    agentBarRow(breakdown, maxScale: maxTokens)
                }
            }
            .padding(16)
            .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(DesignTokens.borderSubtle, lineWidth: 1)
            )
        }
    }

    private var legendRow: some View {
        HStack(spacing: 12) {
            legendItem("AgentKit (ak)", DesignTokens.ownerAgentKit)
            legendItem("Other External", DesignTokens.ownerExternal)
            legendItem("SkillX Library", DesignTokens.statusSynced)
            legendItem("Unmanaged", DesignTokens.budgetUnmanagedBar)
        }
    }

    private func legendItem(_ label: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2)
                .fill(color)
                .frame(width: 9, height: 9)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    private func agentBarRow(_ b: AgentTokenBreakdown, maxScale: Int) -> some View {
        let isOverSoftBudget = b.totalTokens > TokenEstimator.softBudgetLimit
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                HStack(spacing: 7) {
                    AgentIconView(agentId: b.agentId, size: 15)
                    Text(b.agentDisplayName)
                        .font(.system(size: 13, weight: .medium))
                    if b.inheritedCount > 0 {
                        Text("+\(b.inheritedCount) via ~/.agents")
                            .font(.system(size: 10.5, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(DesignTokens.surfaceElevated, in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text("~\(DesignTokens.formatTokens(b.totalTokens)) tokens · \(b.activeCount) skills")
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(isOverSoftBudget ? DesignTokens.statusDriftedText : .secondary)
            }

            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                let scale = CGFloat(max(maxScale, 1))
                let akW = width * CGFloat(b.agentKitTokens) / scale
                let extW = width * CGFloat(b.otherExternalTokens) / scale
                let sxW = width * CGFloat(b.skillXTokens) / scale
                let unmW = width * CGFloat(b.unmanagedTokens) / scale
                let markerX = width * CGFloat(TokenEstimator.softBudgetLimit) / scale

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(DesignTokens.borderSubtle)
                        .frame(height: 12)

                    HStack(spacing: 1) {
                        if akW > 0 { Rectangle().fill(DesignTokens.ownerAgentKit).frame(width: akW) }
                        if extW > 0 { Rectangle().fill(DesignTokens.ownerExternal).frame(width: extW) }
                        if sxW > 0 { Rectangle().fill(DesignTokens.statusSynced).frame(width: sxW) }
                        if unmW > 0 { Rectangle().fill(DesignTokens.budgetUnmanagedBar).frame(width: unmW) }
                    }
                    .frame(height: 12)
                    .clipShape(RoundedRectangle(cornerRadius: 5))

                    // 15,000 soft-budget reference marker
                    Rectangle()
                        .fill(DesignTokens.statusDrifted.opacity(0.85))
                        .frame(width: 1.5, height: 18)
                        .offset(x: min(markerX, width - 2))
                        .help("Soft recommended metadata budget: 15,000 tokens")
                }
            }
            .frame(height: 18)

            HStack(spacing: 12) {
                Text("ak: \(DesignTokens.formatTokens(b.agentKitTokens))")
                Text("other ext: \(DesignTokens.formatTokens(b.otherExternalTokens))")
                Text("SX: \(DesignTokens.formatTokens(b.skillXTokens))")
                Text("local: \(DesignTokens.formatTokens(b.unmanagedTokens))")
            }
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(.tertiary)
        }
    }

    // MARK: - Clickable Health & Drift Checklist

    private var healthChecklistCard: some View {
        let issues = store.actionableIssueSkills
        return VStack(alignment: .leading, spacing: 10) {
            Text("ACTIONABLE HEALTH & DRIFT CHECKLIST (\(issues.count))")
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(.secondary)

            if issues.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(DesignTokens.statusSynced)
                    Text("All scanned skills pass spec validation with zero broken symlinks or content drift.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 10))
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(Array(issues.enumerated()), id: \.element.id) { idx, skill in
                        if idx > 0 { Divider().overlay(DesignTokens.borderSubtle) }
                        ChecklistIssueRow(skill: skill) {
                            store.jumpToSkill(skill, tab: skill.isDrifted ? .diff : .overview)
                        }
                    }
                }
                .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(DesignTokens.borderSubtle, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }
}

private struct ChecklistIssueRow: View {
    let skill: SkillRecord
    let action: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: skill.hasErrors ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(skill.hasErrors ? DesignTokens.statusError : DesignTokens.statusDrifted)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(skill.name.rawValue)
                            .font(.system(size: 13, weight: .medium))
                        OwnershipBadge(tier: skill.ownership, isProjectScope: skill.isProjectScope)
                    }
                    Text(skill.healthFindings.first?.message ?? "Content diverged across mounted directories.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11))
                    .foregroundStyle(isHovered ? .secondary : .tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHovered ? DesignTokens.surfaceHover : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
