import SwiftUI
import Darwin
import SkillXCore

struct DiffSyncTab: View {
    @Bindable var store: AppStore
    let skill: SkillRecord

    @State private var instances: [SkillInstance] = []
    @State private var leftInstanceID: String = ""
    @State private var rightInstanceID: String = ""
    @State private var selectedRelativeFile: String = "SKILL.md"
    @State private var diffRows: [SideBySideDiffRow] = []
    @State private var isIdentical: Bool = false
    @State private var isLoadingDiff: Bool = false
    @State private var instancesRevision: Int = 0

    private var leftInstance: SkillInstance? {
        instances.first { $0.id == leftInstanceID } ?? instances.first
    }

    private var rightInstance: SkillInstance? {
        instances.first { $0.id == rightInstanceID } ?? instances.dropFirst().first
    }

    private var selectableFiles: [String] {
        var files = ["SKILL.md"]
        for f in skill.differingSiblingFiles where !files.contains(f) {
            files.append(f)
        }
        return files
    }

    private var instancesTaskKey: String {
        let instSig = skill.agentInstances.map { "\($0.agentId):\($0.treeHash ?? ""):\($0.mountState.label)" }.joined(separator: "|")
        return "\(skill.id)|\(skill.libraryPath?.path ?? "")|\(instSig)"
    }

    private var diffTaskKey: String {
        "\(skill.id)|\(instancesRevision)|\(leftInstanceID)|\(rightInstanceID)|\(selectedRelativeFile)"
    }

    var body: some View {
        VStack(spacing: 0) {
            if instances.count < 2 {
                ContentUnavailableView(
                    "Single Instance",
                    systemImage: "doc.on.doc",
                    description: Text("This skill is currently present in only one location. Diff & Sync compares two or more mounted directories.")
                )
            } else {
                // Card container matching prototype `.card` for Side-by-Side Diff
                VStack(spacing: 0) {
                    controlsBar
                    Divider().overlay(DesignTokens.borderSubtle)
                    if !skill.differingSiblingFiles.isEmpty {
                        siblingFilesStrip
                        Divider().overlay(DesignTokens.borderSubtle)
                    }
                    columnHeaderBar
                    Divider().overlay(DesignTokens.borderSubtle)
                    diffBody
                }
                .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(DesignTokens.borderSubtle, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 24)
                .padding(.top, 4)
                .padding(.bottom, 20)
            }
        }
        .task(id: instancesTaskKey) {
            await loadComparableInstances()
        }
        .task(id: diffTaskKey) {
            await recomputeDiffAsync()
        }
    }

    // MARK: - Background Instance & Diff Loading (Auto-selects diverging pair!)

    private func loadComparableInstances() async {
        let skillCopy = skill
        let built: [SkillInstance] = await Task.detached(priority: .userInitiated) {
            var list: [SkillInstance] = []
            let validAgents = skillCopy.agentInstances.filter { !$0.mountState.isBroken && $0.mountState.isMounted }
            if let libPath = skillCopy.libraryPath {
                let canonLib = RootPathValidator.canonicalize(libPath).path
                // Reuse already-scanned symlink hashes pointing to the canonical library copy when available
                let existingLibMatch = validAgents.first { inst in
                    guard let resolved = inst.resolvedPath else { return false }
                    return RootPathValidator.canonicalize(resolved).path == canonLib
                }
                let skillMDHash: String?
                let treeHash: String?
                if let match = existingLibMatch, match.treeHash != nil {
                    skillMDHash = match.skillMDHash
                    treeHash = match.treeHash
                } else {
                    let analyzer = DriftAnalyzer()
                    let manifest = analyzer.computeDirectoryManifest(at: libPath)
                    skillMDHash = analyzer.sha256ForFile(at: libPath.appendingPathComponent("SKILL.md"))
                    treeHash = manifest.treeHash
                }
                list.append(SkillInstance(
                    agentId: SkillRecord.libraryAgentId,
                    agentDisplayName: "SkillX Library",
                    path: libPath,
                    resolvedPath: libPath,
                    mountState: .copy,
                    ownership: .skillXLibrary,
                    skillMDHash: skillMDHash,
                    treeHash: treeHash,
                    modifiedAt: nil,
                    diskBytes: skillCopy.totalDiskBytes
                ))
            }
            list.append(contentsOf: validAgents)
            return list
        }.value

        guard !Task.isCancelled else { return }
        instances = built

        // Auto-select two instances whose hashes ACTUALLY differ when drifted!
        if let first = built.first {
            leftInstanceID = first.id
            if let diverging = built.dropFirst().first(where: { $0.treeHash != first.treeHash || $0.skillMDHash != first.skillMDHash }) {
                rightInstanceID = diverging.id
            } else {
                rightInstanceID = built.dropFirst().first?.id ?? ""
            }
        } else {
            leftInstanceID = ""
            rightInstanceID = ""
        }
        selectedRelativeFile = skill.differingSiblingFiles.first ?? "SKILL.md"
        instancesRevision &+= 1
    }

    private func recomputeDiffAsync() async {
        guard let left = leftInstance, let right = rightInstance else {
            diffRows = []
            isIdentical = true
            return
        }
        isLoadingDiff = true
        let leftBase = left.resolvedPath ?? left.path
        let rightBase = right.resolvedPath ?? right.path
        let relFile = selectedRelativeFile

        let computed: (identical: Bool, rows: [SideBySideDiffRow]) = await Task.detached(priority: .userInitiated) {
            let leftText = Self.safeReadText(baseDir: leftBase, relativePath: relFile)
            let rightText = Self.safeReadText(baseDir: rightBase, relativePath: relFile)
            if leftText == rightText {
                return (true, [])
            }
            let analyzer = DriftAnalyzer()
            return (false, analyzer.computeSideBySideDiff(left: leftText, right: rightText))
        }.value

        guard !Task.isCancelled else { return }
        isIdentical = computed.identical
        diffRows = computed.rows
        isLoadingDiff = false
    }

    /// Reads text safely with escaping-symlink containment and pre-read `st_size <= 512 KB` guard.
    nonisolated private static func safeReadText(baseDir: URL, relativePath: String) -> String {
        let canonicalBase = RootPathValidator.canonicalize(baseDir)
        let basePrefix = canonicalBase.path.hasSuffix("/") ? canonicalBase.path : canonicalBase.path + "/"
        let fileURL = canonicalBase.appendingPathComponent(relativePath)
        let strict = RootPathValidator.canonicalizeStrict(fileURL)
        let canonicalTarget = strict.url

        guard strict.fullyResolved, canonicalTarget.path.hasPrefix(basePrefix) else {
            return "<Blocked: symlink escapes skill directory>"
        }

        var st = stat()
        guard stat(canonicalTarget.path, &st) == 0 else {
            return ""
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return "<Non-regular file>"
        }
        guard st.st_size <= 512 * 1024 else {
            return "<File exceeds 512 KB diff limit>"
        }
        guard let data = try? Data(contentsOf: canonicalTarget) else {
            return ""
        }
        if data.prefix(4096).contains(0) {
            return "<Binary file>"
        }
        return String(data: data, encoding: .utf8) ?? "<Binary file>"
    }

    private var controlsBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Picker("Left", selection: $leftInstanceID) {
                    ForEach(instances) { inst in
                        Text(instanceSummary(inst)).tag(inst.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)

                Image(systemName: "arrow.left.arrow.right")
                    .foregroundStyle(.tertiary)
                    .font(.system(size: 11))

                Picker("Right", selection: $rightInstanceID) {
                    ForEach(instances) { inst in
                        Text(instanceSummary(inst)).tag(inst.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }

            HStack(spacing: 8) {
                if skill.isProtected {
                    Label("Read-only: cannot merge or overwrite \(skill.ownership.displayLabel)", systemImage: "lock.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(DesignTokens.ownershipColor(for: skill.ownership))
                } else if store.activeScope.isProject {
                    if let left = leftInstance, let right = rightInstance {
                        let sameSelection = (left.id == right.id)
                        let leftIsProject = (left.agentId != SkillRecord.libraryAgentId)
                        let rightIsProject = (right.agentId != SkillRecord.libraryAgentId)
                        let canSyncPair = !sameSelection && leftIsProject && rightIsProject

                        Button {
                            store.requestIntraProjectSync(
                                skill: skill,
                                preferredSourceAgentId: left.agentId,
                                preferredDestinationIds: [right.agentId]
                            )
                        } label: {
                            Label("Sync Left → Right…", systemImage: "arrow.right")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(store.isLockfileGuardTripped || !canSyncPair)

                        Button {
                            store.requestIntraProjectSync(
                                skill: skill,
                                preferredSourceAgentId: right.agentId,
                                preferredDestinationIds: [left.agentId]
                            )
                        } label: {
                            Label("Sync Right → Left…", systemImage: "arrow.left")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(store.isLockfileGuardTripped || !canSyncPair)

                        if leftIsProject {
                            Button {
                                store.requestPromoteToLibrary(skill: skill, sourceURL: left.resolvedPath ?? left.path)
                            } label: {
                                Label("Promote Left to Library…", systemImage: "arrow.up.to.line")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(store.isLockfileGuardTripped)
                        }
                    }
                } else {
                    if let left = leftInstance {
                        Button {
                            store.requestMoveToLibrary(skill: skill, canonicalSource: left.resolvedPath ?? left.path)
                        } label: {
                            Label("Use Left & Move to Library…", systemImage: "arrow.up.doc")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(store.isLockfileGuardTripped)
                    }
                    if let right = rightInstance {
                        Button {
                            store.requestMoveToLibrary(skill: skill, canonicalSource: right.resolvedPath ?? right.path)
                        } label: {
                            Label("Use Right & Move to Library…", systemImage: "arrow.up.doc")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(store.isLockfileGuardTripped)
                    }
                }
                Spacer()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(DesignTokens.surfaceElevated)
    }

    private var columnHeaderBar: some View {
        HStack(spacing: 0) {
            HStack {
                Text(leftInstance?.agentDisplayName ?? "Left")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                Spacer()
                Text(leftInstance?.treeHash.map { String($0.prefix(8)) } ?? "—")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)

            Divider().overlay(DesignTokens.borderSubtle)

            HStack {
                Text(rightInstance?.agentDisplayName ?? "Right")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                Spacer()
                Text(rightInstance?.treeHash.map { String($0.prefix(8)) } ?? "—")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
        }
        .frame(height: 30)
        .background(DesignTokens.surfaceCard)
    }

    private var siblingFilesStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text("Changed files:")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
                ForEach(selectableFiles, id: \.self) { rel in
                    let isSelected = selectedRelativeFile == rel
                    let isDiffering = skill.differingSiblingFiles.contains(rel)
                    Button {
                        selectedRelativeFile = rel
                    } label: {
                        HStack(spacing: 4) {
                            if isDiffering {
                                Circle()
                                    .fill(DesignTokens.statusDrifted)
                                    .frame(width: 6, height: 6)
                            }
                            Text(rel)
                                .font(.system(size: 11, design: .monospaced))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            isSelected ? DesignTokens.selectedBg : DesignTokens.surfaceWindow,
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(isSelected ? DesignTokens.selectedBorder : DesignTokens.borderSubtle, lineWidth: 1)
                        )
                        .foregroundStyle(isSelected ? .primary : .secondary)
                        .contentShape(RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
        .frame(height: 36)
        .background(DesignTokens.surfaceCard)
    }

    @ViewBuilder
    private var diffBody: some View {
        if isLoadingDiff {
            ProgressView("Computing diff…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isIdentical {
            VStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(DesignTokens.statusSynced)
                Text("'\(selectedRelativeFile)' is byte-identical between these two locations.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            SideBySideDiffTableView(rows: diffRows)
        }
    }

    private func instanceSummary(_ inst: SkillInstance) -> String {
        let shortHash = inst.treeHash.map { String($0.prefix(7)) } ?? "—"
        return "\(inst.agentDisplayName) (\(inst.mountState.label) · \(shortHash))"
    }
}

/// Reusable Side-by-Side Diff Viewer used by both `DiffSyncTab` and `HistoryTab`.
struct SideBySideDiffTableView: View {
    let rows: [SideBySideDiffRow]

    var body: some View {
        GeometryReader { geo in
            let halfWidth = max(280, (geo.size.width - 1) / 2)
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        HStack(spacing: 0) {
                            diffHalf(
                                lineNumber: row.leftLineNumber,
                                text: row.leftText,
                                background: (row.kind == .removed || row.kind == .modified) ? DesignTokens.diffDelBg : Color.clear,
                                gutterPrefix: (row.kind == .removed || row.kind == .modified) ? "-" : " ",
                                width: halfWidth
                            )
                            Divider().overlay(DesignTokens.borderSubtle)
                            diffHalf(
                                lineNumber: row.rightLineNumber,
                                text: row.rightText,
                                background: (row.kind == .added || row.kind == .modified) ? DesignTokens.diffAddBg : Color.clear,
                                gutterPrefix: (row.kind == .added || row.kind == .modified) ? "+" : " ",
                                width: halfWidth
                            )
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 6)
                .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
            }
        }
        .background(DesignTokens.surfaceWindow)
    }

    private func diffHalf(
        lineNumber: Int?,
        text: String?,
        background: Color,
        gutterPrefix: String,
        width: CGFloat
    ) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(lineNumber.map(String.init) ?? "")
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .frame(width: 34, alignment: .trailing)

            Text(text != nil ? gutterPrefix : " ")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 10)

            Text(text ?? "")
                .font(.system(size: 11.5, design: .monospaced))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .frame(minWidth: width, alignment: .leading)
        .background(background)
    }
}
