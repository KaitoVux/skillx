import SwiftUI
import SkillXCore

struct OverviewMountsTab: View {
    @Bindable var store: AppStore
    let skill: SkillRecord

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                agentMatrixCard
                healthAndMetadataCard
                skillMarkdownPreviewCard
            }
            .padding(.horizontal, 24)
            .padding(.top, 4)
            .padding(.bottom, 28)
        }
    }

    // MARK: - Agent Mount Matrix Card (Prototype 4-column single-line grid)

    private var agentMatrixCard: some View {
        let isInheritedGlobal = store.isInheritedFromGlobal(skill)
        let displayTargets = isInheritedGlobal
            ? store.settings.targets.filter(\.isEnabled)
            : store.activeDisplayTargets.filter(\.isEnabled)

        return VStack(spacing: 0) {
            // Card Header bar inside the card
            HStack {
                Text(isInheritedGlobal
                     ? "GLOBAL AGENT MOUNTS (INHERITED)"
                     : (store.activeScope.isProject ? "PROJECT AGENT MOUNT MATRIX" : "AGENT MOUNT MATRIX"))
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(.tertiary)
                Spacer()
                if isInheritedGlobal {
                    Label("Read-only in Project view", systemImage: "globe")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DesignTokens.accentPrimary)
                } else if skill.isProtected {
                    Label("Locked by external manager", systemImage: "lock.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DesignTokens.ownershipColor(for: skill.ownership))
                } else if let ws = store.activeScope.projectWorkspace {
                    Text("Mount: \(ws.effectiveMountMode(defaults: store.settings).shortLabel) · Sync: \(ws.effectiveSyncMode(defaults: store.settings).shortLabel)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else if skill.ownership.isUnmanagedLocal {
                    Text("Move to Library to toggle symlinks")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    Text("Symlinked from ~/.skillx/library/\(skill.name.rawValue)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(DesignTokens.statusSyncedText)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(DesignTokens.surfaceCard)

            Divider().overlay(DesignTokens.borderSubtle)

            ForEach(Array(displayTargets.enumerated()), id: \.element.id) { index, target in
                if index > 0 {
                    Divider().overlay(DesignTokens.borderSubtle)
                }
                agentRow(for: target, isInheritedGlobal: isInheritedGlobal)
            }
        }
        .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(DesignTokens.borderSubtle, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private func agentRow(for target: AgentTarget, isInheritedGlobal: Bool) -> some View {
        let instance = skill.agentInstances.first { $0.agentId == target.id }
        let state = instance?.mountState ?? .notMounted
        let inherited = store.inheritedInstance(of: skill, for: target)
        let isInheritedOnly = !state.isMounted && inherited != nil
        let isRedundantDuplicate = state.isMounted && !state.isBroken && inherited != nil
        let isMountedSymlink: Bool = {
            if case .symlink = state { return true }
            return false
        }()
        let displayPath: String = {
            if isInheritedOnly, let inherited {
                if !isInheritedGlobal,
                   let ws = store.activeScope.projectWorkspace,
                   let inheritedTarget = ws.agentTargets.first(where: { $0.id == inherited.agentId }) {
                    return "\(inheritedTarget.relativeSkillsPath) (inherited)"
                }
                if let globalInherited = store.settings.targets.first(where: { $0.id == inherited.agentId }) {
                    return "\(globalInherited.skillsPath) (inherited)"
                }
                return "\(inherited.agentDisplayName) (inherited)"
            }
            if !isInheritedGlobal,
               let ws = store.activeScope.projectWorkspace,
               let projTarget = ws.agentTargets.first(where: { $0.id == target.id }) {
                return projTarget.relativeSkillsPath
            }
            return target.skillsPath
        }()

        HStack(spacing: 12) {
            // Col 1: Agent brand icon + name (148pt)
            HStack(spacing: 8) {
                AgentIconView(agentId: target.id, size: 15)
                Text(target.displayName)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
            }
            .frame(width: 148, alignment: .leading)

            // Col 2: Monospace path (flexible)
            Text(displayPath)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            // Col 3: State Tag (196pt with fixedSize pills so text never wraps mid-word)
            HStack(spacing: 6) {
                if isInheritedOnly {
                    inheritedSharedPill(inherited!, isInheritedGlobal: isInheritedGlobal)
                } else {
                    mountStatePill(state)
                    if store.activeScope.isProject && !isInheritedGlobal, let inst = instance, let gitLabel = inst.gitTrackingState.badgeLabel {
                        let color: Color = inst.gitTrackingState == .tracked
                            ? DesignTokens.gitTracked
                            : (inst.gitTrackingState == .ignoredOrExcluded ? DesignTokens.statusSyncedText : DesignTokens.statusDriftedText)
                        Text(gitLabel)
                            .font(.system(size: 9.5, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(color)
                    } else if isRedundantDuplicate {
                        Text("+ Shared")
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(DesignTokens.surfaceHover, in: RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(DesignTokens.borderSubtle, lineWidth: 1))
                            .foregroundStyle(.secondary)
                            .help("\(target.displayName) already reads shared skills automatically; direct mount is optional.")
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(width: 196, alignment: .leading)

            // Col 4: Lock or Switch (52pt)
            Group {
                if isInheritedGlobal {
                    Image(systemName: "globe")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                        .help("Inherited from Global Scope (~) — switch to Global to change mounts")
                        .accessibilityLabel("Inherited from Global Scope")
                } else if skill.isProtected {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(DesignTokens.ownershipColor(for: skill.ownership))
                        .help("Read-only: managed by \(skill.ownership.displayLabel)")
                        .accessibilityLabel("Locked by \(skill.ownership.displayLabel)")
                } else if !target.supportsSymlinkMount {
                    Text("Manual")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else if let ws = store.activeScope.projectWorkspace {
                    let isDirectPersonalLibLink: Bool = {
                        if case .symlink = state, skill.ownership.isSkillXManaged { return true }
                        return false
                    }()
                    let isCurrentlyOn = state.isMounted && !state.isBroken
                    Toggle("", isOn: Binding<Bool>(
                        get: { isCurrentlyOn },
                        set: { desired in
                            if desired {
                                if skill.isAvailableFromLibraryOnly || skill.ownership.isSkillXManaged {
                                    store.requestMountToProject(skillName: skill.name, preselectedAgentIds: [target.id])
                                } else {
                                    store.requestIntraProjectSync(skill: skill, preferredDestinationIds: [target.id])
                                }
                            } else if isDirectPersonalLibLink,
                                      let projTarget = ws.agentTargets.first(where: { $0.id == target.id }) {
                                store.unmountPersonalFromProject(skill: skill, target: projTarget)
                            }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(store.isLockfileGuardTripped || store.isExecutingMutation || (isCurrentlyOn && !isDirectPersonalLibLink))
                    .help((isCurrentlyOn && !isDirectPersonalLibLink)
                          ? "Repo files & relative symlinks are removed via 'Delete from Project…' to protect Git-tracked files."
                          : "Toggle \(skill.name.rawValue) in \(target.displayName)")
                    .accessibilityLabel("Toggle \(skill.name.rawValue) in \(target.displayName)")
                } else if skill.ownership.isSkillXManaged {
                    Toggle("", isOn: Binding<Bool>(
                        get: { isMountedSymlink },
                        set: { desired in
                            store.toggleMount(skill: skill, target: target, mount: desired)
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(store.isLockfileGuardTripped || store.isExecutingMutation)
                    .accessibilityLabel("Mount \(skill.name.rawValue) in \(target.displayName)")
                } else {
                    Toggle("", isOn: Binding<Bool>(
                        get: { state.isMounted },
                        set: { _ in
                            store.requestMoveToLibrary(skill: skill)
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(store.isLockfileGuardTripped)
                    .help("Move to SkillX Library first to sync symlinks across agents")
                    .accessibilityLabel("Move \(skill.name.rawValue) to SkillX Library")
                }
            }
            .frame(width: 48, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9.5)
    }

    @ViewBuilder
    private func inheritedSharedPill(_ inherited: SkillInstance, isInheritedGlobal: Bool = false) -> some View {
        let isAk = inherited.ownership.isAgentKit
        let fg = isAk ? DesignTokens.ownerAgentKit : DesignTokens.ownerExternal
        let bg = isAk ? DesignTokens.ownerAgentKit.opacity(0.14) : DesignTokens.surfaceHover
        let inheritedShortRoot: String = {
            if !isInheritedGlobal,
               let ws = store.activeScope.projectWorkspace,
               let t = ws.agentTargets.first(where: { $0.id == inherited.agentId }) {
                return t.relativeSkillsPath.replacingOccurrences(of: "/skills", with: "")
            }
            if let t = store.settings.targets.first(where: { $0.id == inherited.agentId }) {
                return t.skillsPath.replacingOccurrences(of: "/skills", with: "")
            }
            return inherited.agentDisplayName
        }()
        HStack(spacing: 4) {
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: 9.5))
            Text(isAk ? "ak via \(inheritedShortRoot)" : "via \(inheritedShortRoot)")
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(bg, in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(fg.opacity(0.25), lineWidth: 1))
        .foregroundStyle(fg)
        .help("Active automatically via shared root \(inheritedShortRoot)")
    }

    @ViewBuilder
    private func mountStatePill(_ state: MountState) -> some View {
        switch state {
        case .notMounted:
            Text("—")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
        default:
            let (bg, fg, symbol): (Color, Color, String) = {
                switch state {
                case .symlink:
                    return (DesignTokens.statusSynced.opacity(0.14), DesignTokens.statusSyncedText, "link")
                case .relativeSymlink:
                    return (DesignTokens.accentPrimary.opacity(0.15), DesignTokens.accentPrimary, "arrow.turn.down.right")
                case .copy:
                    return (DesignTokens.statusDrifted.opacity(0.14), DesignTokens.statusDriftedText, "doc.on.doc")
                case .agentKitCopy:
                    return (DesignTokens.ownerAgentKit.opacity(0.14), DesignTokens.ownerAgentKit, "lock.fill")
                case .brokenSymlink:
                    return (DesignTokens.statusError.opacity(0.15), DesignTokens.statusErrorText, "exclamationmark.triangle.fill")
                case .notMounted:
                    return (.clear, .secondary, "minus")
                }
            }()

            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 9.5))
                Text(state.label)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(bg, in: RoundedRectangle(cornerRadius: 5))
            .foregroundStyle(fg)
        }
    }

    // MARK: - Frontmatter & Health Card (Seamless 3-column metrics strip + KV grid)

    private var healthAndMetadataCard: some View {
        VStack(spacing: 0) {
            HStack {
                Text("FRONTMATTER & HEALTH")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(.tertiary)
                Spacer()
                if skill.hasSensitiveFiles {
                    Label("Contains .env / key", systemImage: "key.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DesignTokens.statusDriftedText)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider().overlay(DesignTokens.borderSubtle)

            // Seamless 3-column metrics strip separated by 1px dividers (matching prototype `.metrics-grid`)
            HStack(spacing: 0) {
                metricCell(
                    label: "Spec Status",
                    value: (skill.frontmatter?.isValidSpec == true) ? "Valid" : "Issues",
                    symbol: (skill.frontmatter?.isValidSpec == true) ? "checkmark.circle.fill" : "exclamationmark.octagon.fill",
                    tint: (skill.frontmatter?.isValidSpec == true) ? DesignTokens.statusSyncedText : DesignTokens.statusErrorText
                )
                Divider().overlay(DesignTokens.borderSubtle)
                metricCell(
                    label: "Metadata Tokens / turn",
                    value: "~\(DesignTokens.formatTokens(skill.estimatedMetadataTokens))",
                    symbol: "cpu",
                    tint: DesignTokens.accentPrimary
                )
                Divider().overlay(DesignTokens.borderSubtle)
                metricCell(
                    label: "Disk Footprint",
                    value: DesignTokens.formatBytes(skill.totalDiskBytes),
                    symbol: "internaldrive",
                    tint: .secondary
                )
            }
            .frame(height: 62)

            Divider().overlay(DesignTokens.borderSubtle)

            // 2-column YAML frontmatter grid
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 7) {
                frontmatterRow("name", skill.frontmatter?.name ?? "—")
                frontmatterRow("version", skill.version ?? "—")
                frontmatterRow("license", skill.frontmatter?.license ?? "—")
                frontmatterRow("compatibility", skill.frontmatter?.compatibility ?? "—")
                if let lib = skill.libraryPath {
                    frontmatterRow("library", DesignTokens.shortenHomePath(lib.path))
                }
                if skill.hasSensitiveFiles {
                    frontmatterRow("sensitive", skill.sensitiveFiles.joined(separator: ", "))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if !skill.healthFindings.isEmpty {
                Divider().overlay(DesignTokens.borderSubtle)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(skill.healthFindings) { finding in
                        HStack(alignment: .top, spacing: 8) {
                            let iconName: String = {
                                switch finding.severity {
                                case .error: return "xmark.octagon.fill"
                                case .warning: return "exclamationmark.triangle.fill"
                                case .info: return "info.circle.fill"
                                }
                            }()
                            let iconColor: Color = {
                                switch finding.severity {
                                case .error: return DesignTokens.statusError
                                case .warning: return DesignTokens.statusDrifted
                                case .info: return DesignTokens.accentPrimary
                                }
                            }()
                            Image(systemName: iconName)
                                .foregroundStyle(iconColor)
                                .font(.system(size: 12))
                            Text(finding.message)
                                .font(.system(size: 12))
                                .foregroundStyle(finding.severity == .info ? .secondary : .primary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
        .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(DesignTokens.borderSubtle, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func metricCell(label: String, value: String, symbol: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .foregroundStyle(tint)
                Text(value)
                    .font(.system(size: 15, weight: .semibold))
                    .monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
    }

    private func frontmatterRow(_ key: String, _ value: String) -> some View {
        GridRow {
            Text(key)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 110, alignment: .leading)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
    }

    // MARK: - SKILL.md Preview Card

    private var skillMarkdownPreviewCard: some View {
        VStack(spacing: 0) {
            HStack {
                Text("SKILL.MD PREVIEW")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(.tertiary)
                Spacer()
                if let primaryURL = skill.primarySourceURL?.appendingPathComponent("SKILL.md") {
                    Button {
                        store.openInEditor(url: primaryURL)
                    } label: {
                        Label("Open in Editor", systemImage: "square.and.pencil")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider().overlay(DesignTokens.borderSubtle)

            VStack(alignment: .leading, spacing: 8) {
                let bodyText = skill.frontmatter?.body ?? ""
                if bodyText.isEmpty {
                    Text("No Markdown instructions found in SKILL.md.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                } else {
                    MarkdownSafeText(markdown: bodyText, stripFrontmatter: false)
                        .equatable()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
        }
        .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(DesignTokens.borderSubtle, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Upgraded Rich Safe Markdown Renderer (Fenced Code Blocks, Tables, Lists, https-only Links)

struct MarkdownSafeText: View, Equatable {
    let markdown: String
    var stripFrontmatter: Bool = false

    @State private var renderedBlocks: [RenderedBlock] = []
    @State private var parsedKey: String = ""

    nonisolated static func == (lhs: MarkdownSafeText, rhs: MarkdownSafeText) -> Bool {
        lhs.markdown == rhs.markdown && lhs.stripFrontmatter == rhs.stripFrontmatter
    }

    private enum RenderedBlock: Identifiable, Sendable {
        case heading(id: Int, level: Int, text: AttributedString)
        case paragraph(id: Int, text: AttributedString)
        case codeBlock(id: Int, language: String, code: String)
        case table(id: Int, headers: [AttributedString], rows: [[AttributedString]])
        case listItem(id: Int, bullet: String, text: AttributedString)
        case quote(id: Int, text: AttributedString)
        case divider(id: Int)

        var id: Int {
            switch self {
            case .heading(let id, _, _),
                 .paragraph(let id, _),
                 .codeBlock(let id, _, _),
                 .table(let id, _, _),
                 .listItem(let id, _, _),
                 .quote(let id, _),
                 .divider(let id):
                return id
            }
        }
    }

    private var currentKey: String {
        "\(stripFrontmatter ? "1" : "0"):\(markdown.utf8.count):\(markdown.hashValue)"
    }

    var body: some View {
        let activeBlocks: [RenderedBlock] = {
            if parsedKey == currentKey {
                return renderedBlocks
            }
            // Fast synchronous path for short docs (< 1.5 KB) so tiny previews never flicker
            if markdown.utf8.count < 1_500 {
                return Self.buildRenderedBlocks(from: markdown, stripFrontmatter: stripFrontmatter)
            }
            return renderedBlocks
        }()

        Group {
            if activeBlocks.isEmpty && markdown.utf8.count >= 1_500 && parsedKey != currentKey {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Rendering Markdown…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 8)
            } else {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(activeBlocks) { block in
                        switch block {
                        case .heading(_, let level, let text):
                            Text(text)
                                .font(.system(size: level == 1 ? 16.5 : (level == 2 ? 14.5 : 13), weight: .semibold))
                                .foregroundStyle(.primary)
                                .padding(.top, level == 1 ? 4 : 6)

                        case .paragraph(_, let text):
                            Text(text)
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                                .lineSpacing(3.5)

                        case .codeBlock(_, let lang, let code):
                            VStack(alignment: .leading, spacing: 0) {
                                if !lang.isEmpty {
                                    Text(lang)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 4)
                                    Divider().overlay(DesignTokens.borderSubtle)
                                }
                                ScrollView(.horizontal, showsIndicators: false) {
                                    Text(code)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .textSelection(.enabled)
                                        .padding(10)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(DesignTokens.surfaceWindow, in: RoundedRectangle(cornerRadius: 7))
                            .overlay(RoundedRectangle(cornerRadius: 7).stroke(DesignTokens.borderSubtle, lineWidth: 1))

                        case .table(_, let headers, let rows):
                            ScrollView(.horizontal, showsIndicators: false) {
                                VStack(spacing: 0) {
                                    HStack(spacing: 0) {
                                        ForEach(Array(headers.enumerated()), id: \.offset) { _, h in
                                            Text(h)
                                                .font(.system(size: 11.5, weight: .semibold))
                                                .foregroundStyle(.primary)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .frame(minWidth: 120, maxWidth: 260, alignment: .leading)
                                        }
                                    }
                                    .background(DesignTokens.surfaceElevated)

                                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                                        Divider().overlay(DesignTokens.borderSubtle)
                                        HStack(alignment: .top, spacing: 0) {
                                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                                Text(cell)
                                                    .font(.system(size: 11.5))
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 10)
                                                    .padding(.vertical, 6)
                                                    .frame(minWidth: 120, maxWidth: 260, alignment: .leading)
                                            }
                                        }
                                    }
                                }
                                .background(DesignTokens.surfaceWindow, in: RoundedRectangle(cornerRadius: 7))
                                .overlay(RoundedRectangle(cornerRadius: 7).stroke(DesignTokens.borderSubtle, lineWidth: 1))
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                            }

                        case .listItem(_, let bullet, let text):
                            HStack(alignment: .top, spacing: 7) {
                                Text(bullet)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 14, alignment: .trailing)
                                Text(text)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.secondary)
                                    .lineSpacing(3)
                            }

                        case .quote(_, let text):
                            HStack(spacing: 10) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(DesignTokens.accentPrimary.opacity(0.6))
                                    .frame(width: 3)
                                Text(text)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)

                        case .divider:
                            Divider().overlay(DesignTokens.borderSubtle)
                        }
                    }
                }
            }
        }
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme?.lowercased() == "https" else {
                return .discarded
            }
            return .systemAction
        })
        .task(id: currentKey) {
            let key = currentKey
            guard parsedKey != key else { return }
            let raw = markdown
            let strip = stripFrontmatter
            if raw.utf8.count < 1_500 {
                renderedBlocks = Self.buildRenderedBlocks(from: raw, stripFrontmatter: strip)
                parsedKey = key
                return
            }
            let built = await Task.detached(priority: .userInitiated) {
                Self.buildRenderedBlocks(from: raw, stripFrontmatter: strip)
            }.value
            guard !Task.isCancelled else { return }
            renderedBlocks = built
            parsedKey = key
        }
    }

    private nonisolated static func cleanMarkdown(_ markdown: String, stripFrontmatter: Bool) -> String {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        guard stripFrontmatter, normalized.hasPrefix("---\n") else {
            return normalized
        }
        let lines = normalized.components(separatedBy: "\n")
        for idx in 1..<lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." {
                return lines[(idx + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return normalized
    }

    private nonisolated static func parseInline(_ text: String) -> AttributedString {
        if let attr = try? AttributedString(
            markdown: text,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return attr
        }
        return AttributedString(text)
    }

    private nonisolated static func buildRenderedBlocks(from markdown: String, stripFrontmatter: Bool) -> [RenderedBlock] {
        let source = cleanMarkdown(markdown, stripFrontmatter: stripFrontmatter)
        let lines = source.components(separatedBy: "\n")
        var blocks: [RenderedBlock] = []
        var i = 0
        var nextID = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Fenced code block ```
            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(.codeBlock(id: nextID, language: lang, code: codeLines.joined(separator: "\n")))
                nextID += 1
                continue
            }

            // Pipe table
            if trimmed.hasPrefix("|"), i + 1 < lines.count,
               lines[i + 1].trimmingCharacters(in: .whitespaces).contains("|"),
               lines[i + 1].contains("-") {
                let headers = splitTableRow(trimmed).map(parseInline)
                i += 2 // skip header + separator
                var rows: [[AttributedString]] = []
                while i < lines.count {
                    let rowTrim = lines[i].trimmingCharacters(in: .whitespaces)
                    guard rowTrim.hasPrefix("|") else { break }
                    rows.append(splitTableRow(rowTrim).map(parseInline))
                    i += 1
                }
                blocks.append(.table(id: nextID, headers: headers, rows: rows))
                nextID += 1
                continue
            }

            // Headings
            if trimmed.hasPrefix("### ") {
                blocks.append(.heading(id: nextID, level: 3, text: parseInline(String(trimmed.dropFirst(4)))))
                nextID += 1; i += 1; continue
            }
            if trimmed.hasPrefix("## ") {
                blocks.append(.heading(id: nextID, level: 2, text: parseInline(String(trimmed.dropFirst(3)))))
                nextID += 1; i += 1; continue
            }
            if trimmed.hasPrefix("# ") {
                blocks.append(.heading(id: nextID, level: 1, text: parseInline(String(trimmed.dropFirst(2)))))
                nextID += 1; i += 1; continue
            }

            // Horizontal rule
            if trimmed == "---" || trimmed == "***" {
                blocks.append(.divider(id: nextID))
                nextID += 1; i += 1; continue
            }

            // Blockquote
            if trimmed.hasPrefix("> ") {
                blocks.append(.quote(id: nextID, text: parseInline(String(trimmed.dropFirst(2)))))
                nextID += 1; i += 1; continue
            }

            // Unordered list
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                blocks.append(.listItem(id: nextID, bullet: "•", text: parseInline(String(trimmed.dropFirst(2)))))
                nextID += 1; i += 1; continue
            }

            // Numbered list
            if let dotIdx = trimmed.firstIndex(of: "."),
               trimmed[..<dotIdx].allSatisfy(\.isNumber),
               !trimmed[..<dotIdx].isEmpty,
               trimmed.index(after: dotIdx) < trimmed.endIndex,
               trimmed[trimmed.index(after: dotIdx)] == " " {
                let num = String(trimmed[..<dotIdx]) + "."
                let body = String(trimmed[trimmed.index(dotIdx, offsetBy: 2)...])
                blocks.append(.listItem(id: nextID, bullet: num, text: parseInline(body)))
                nextID += 1; i += 1; continue
            }

            // Paragraph (coalesce consecutive plain lines)
            var paraLines = [trimmed]
            i += 1
            while i < lines.count {
                let nextTrim = lines[i].trimmingCharacters(in: .whitespaces)
                if nextTrim.isEmpty ||
                   nextTrim.hasPrefix("#") ||
                   nextTrim.hasPrefix("```") ||
                   nextTrim.hasPrefix("- ") ||
                   nextTrim.hasPrefix("* ") ||
                   nextTrim.hasPrefix("> ") ||
                   nextTrim.hasPrefix("|") ||
                   nextTrim == "---" {
                    break
                }
                paraLines.append(nextTrim)
                i += 1
            }
            blocks.append(.paragraph(id: nextID, text: parseInline(paraLines.joined(separator: " "))))
            nextID += 1
        }

        return blocks
    }

    private nonisolated static func splitTableRow(_ row: String) -> [String] {
        var trimmed = row.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        return trimmed.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
