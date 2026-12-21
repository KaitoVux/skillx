import SwiftUI
import AppKit
import QuickLook
import SkillXCore

/// Tab 3: Virtualized collapsible directory tree + async inline file preview + SwiftUI native Quick Look.
struct FilesTreeTab: View {
    @Bindable var store: AppStore
    let skill: SkillRecord

    @State private var rootNode: SkillFileNode?
    @State private var visibleRows: [FlattenedTreeRow] = []
    @State private var totalEntryCount: Int = 0
    @State private var isLoadingTree: Bool = false
    @State private var expandedPaths: Set<String> = []
    @State private var activeRowPath: String?
    @State private var previewedNode: SkillFileNode?
    @State private var markdownMode: MarkdownPreviewMode = .rendered
    @State private var quickLookURL: URL?
    @State private var previewPayload: LoadedFilePreview = .idle

    @State private var treeLoadTask: Task<Void, Never>?
    @State private var fileLoadTask: Task<Void, Never>?
    @FocusState private var isTreeFocused: Bool

    private static let maxInlineBytes: Int64 = 512 * 1024 // 512 KB
    private static let maxInlineImageBytes: Int64 = 10 * 1024 * 1024 // 10 MB

    enum MarkdownPreviewMode: String, CaseIterable {
        case rendered = "Rendered"
        case raw = "Raw"
    }

    var body: some View {
        HSplitView {
            treePane
                .frame(minWidth: 230, idealWidth: 264, maxWidth: 360)
            FilePreviewPane(
                node: previewedNode,
                payload: previewPayload,
                markdownMode: $markdownMode,
                onCopyText: { text, name in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    store.showToast(title: "Copied '\(name)' to clipboard")
                },
                onOpenInEditor: { url in
                    store.openInEditor(url: url)
                },
                onQuickLook: { url in
                    quickLookURL = url
                }
            )
            .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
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
        .quickLookPreview($quickLookURL)
        .onAppear { loadTree() }
        .onChange(of: skill.id) { _, _ in
            quickLookURL = nil
            loadTree()
        }
        .onChange(of: store.selectedInspectorTab) { _, newTab in
            if newTab != .files {
                quickLookURL = nil
            }
        }
        .onDisappear {
            quickLookURL = nil
            treeLoadTask?.cancel()
            fileLoadTask?.cancel()
        }
    }

    // MARK: - Left Pane: Virtualized Collapsible Directory Tree

    private var treePane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("FILES")
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(.tertiary)

                if totalEntryCount > 0 {
                    Text("\(totalEntryCount)")
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(DesignTokens.surfaceInput, in: Capsule())
                }

                Spacer(minLength: 4)

                if !expandedPaths.isEmpty {
                    Button {
                        expandedPaths.removeAll()
                        rebuildVisibleRows()
                    } label: {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 20)
                            .background(DesignTokens.surfaceInput, in: RoundedRectangle(cornerRadius: 4))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Collapse all folders")
                    .accessibilityLabel("Collapse all folders")
                }

                if let root = rootNode {
                    Text(root.name + "/")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(DesignTokens.surfaceElevated)

            Divider().overlay(DesignTokens.borderSubtle)

            if isLoadingTree {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading files…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !visibleRows.isEmpty {
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(visibleRows) { row in
                                FileTreeRowView(
                                    row: row,
                                    isActive: activeRowPath == row.id,
                                    isPreviewed: previewedNode?.relativePath == row.id,
                                    onTap: {
                                        isTreeFocused = true
                                        handleRowTap(row)
                                    }
                                )
                                .id(row.id)
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                    }
                    .focusable()
                    .focusEffectDisabled()
                    .focused($isTreeFocused)
                    .onKeyPress(.downArrow) {
                        moveSelection(by: 1, scrollProxy: scrollProxy)
                    }
                    .onKeyPress(.upArrow) {
                        moveSelection(by: -1, scrollProxy: scrollProxy)
                    }
                    .onKeyPress(.rightArrow) {
                        handleRightArrow(scrollProxy: scrollProxy)
                    }
                    .onKeyPress(.leftArrow) {
                        handleLeftArrow(scrollProxy: scrollProxy)
                    }
                    .onKeyPress(.return) {
                        guard let current = currentActiveRow else { return .ignored }
                        handleRowTap(current)
                        return .handled
                    }
                    .onKeyPress(.space) {
                        guard isTreeFocused,
                              let node = previewedNode,
                              !node.isDirectory,
                              !node.isEscapingSymlink else {
                            return .ignored
                        }
                        quickLookURL = (quickLookURL == node.url) ? nil : node.url
                        return .handled
                    }
                }
            } else {
                ContentUnavailableView(
                    "No Files",
                    systemImage: "folder.badge.questionmark",
                    description: Text("No readable directory found for this skill.")
                )
            }
        }
        .background(DesignTokens.surfaceList)
    }

    // MARK: - Tree Interaction & Keyboard Navigation

    private var currentActiveRow: FlattenedTreeRow? {
        if let activeRowPath, let row = visibleRows.first(where: { $0.id == activeRowPath }) {
            return row
        }
        if let previewPath = previewedNode?.relativePath,
           let row = visibleRows.first(where: { $0.id == previewPath }) {
            return row
        }
        return visibleRows.first
    }

    private func handleRowTap(_ row: FlattenedTreeRow) {
        activeRowPath = row.id
        if row.node.isDirectory {
            toggleDirectory(row.node)
            if previewedNode == nil {
                previewedNode = row.node
                previewPayload = .directory(itemCount: row.childCount)
            }
        } else {
            openFilePreview(row.node)
        }
    }

    private func toggleDirectory(_ node: SkillFileNode) {
        if expandedPaths.contains(node.relativePath) {
            expandedPaths.remove(node.relativePath)
        } else {
            expandedPaths.insert(node.relativePath)
        }
        rebuildVisibleRows()
    }

    private func moveSelection(by delta: Int, scrollProxy: ScrollViewProxy) -> KeyPress.Result {
        guard !visibleRows.isEmpty else { return .ignored }
        let currentIdx = currentActiveRow.flatMap { active in
            visibleRows.firstIndex(where: { $0.id == active.id })
        } ?? 0
        let nextIdx = max(0, min(visibleRows.count - 1, currentIdx + delta))
        let target = visibleRows[nextIdx]
        activeRowPath = target.id
        scrollProxy.scrollTo(target.id, anchor: nil)
        if !target.node.isDirectory {
            openFilePreview(target.node)
        }
        return .handled
    }

    private func handleRightArrow(scrollProxy: ScrollViewProxy) -> KeyPress.Result {
        guard let current = currentActiveRow, current.node.isDirectory else { return .ignored }
        if !current.isExpanded {
            expandedPaths.insert(current.id)
            rebuildVisibleRows()
        } else if let idx = visibleRows.firstIndex(where: { $0.id == current.id }),
                  idx + 1 < visibleRows.count,
                  visibleRows[idx + 1].parentPath == current.id {
            let firstChild = visibleRows[idx + 1]
            activeRowPath = firstChild.id
            scrollProxy.scrollTo(firstChild.id, anchor: nil)
            if !firstChild.node.isDirectory {
                openFilePreview(firstChild.node)
            }
        }
        return .handled
    }

    private func handleLeftArrow(scrollProxy: ScrollViewProxy) -> KeyPress.Result {
        guard let current = currentActiveRow else { return .ignored }
        if current.node.isDirectory && current.isExpanded {
            expandedPaths.remove(current.id)
            rebuildVisibleRows()
            return .handled
        }
        if let parentPath = current.parentPath {
            activeRowPath = parentPath
            scrollProxy.scrollTo(parentPath, anchor: nil)
            return .handled
        }
        return .ignored
    }

    // MARK: - Flattening (O(visible nodes) for true LazyVStack virtualization)

    private func rebuildVisibleRows() {
        guard let children = rootNode?.children else {
            visibleRows = []
            return
        }
        var flattened: [FlattenedTreeRow] = []
        flattened.reserveCapacity(min(totalEntryCount, 256))

        func appendNodes(_ nodes: [SkillFileNode], depth: Int, parentPath: String?) {
            for node in nodes {
                let expanded = node.isDirectory && expandedPaths.contains(node.relativePath)
                let count = node.children?.count ?? 0
                let sizeLabel = node.isDirectory
                    ? "\(count)"
                    : DesignTokens.formatBytes(node.sizeBytes)
                flattened.append(FlattenedTreeRow(
                    id: node.relativePath,
                    node: node,
                    depth: depth,
                    parentPath: parentPath,
                    isExpanded: expanded,
                    childCount: count,
                    formattedSize: sizeLabel
                ))
                if expanded, let subChildren = node.children, !subChildren.isEmpty {
                    appendNodes(subChildren, depth: depth + 1, parentPath: node.relativePath)
                }
            }
        }

        appendNodes(children, depth: 0, parentPath: nil)
        visibleRows = flattened
    }

    private nonisolated static func countEntries(in node: SkillFileNode) -> Int {
        guard let children = node.children else { return 0 }
        var count = children.count
        for child in children where child.isDirectory {
            count += countEntries(in: child)
        }
        return count
    }

    // MARK: - Async Off-Main-Thread Loading

    private func loadTree() {
        treeLoadTask?.cancel()
        fileLoadTask?.cancel()

        guard let sourceURL = skill.primarySourceURL else {
            rootNode = nil
            visibleRows = []
            totalEntryCount = 0
            activeRowPath = nil
            previewedNode = nil
            previewPayload = .idle
            isLoadingTree = false
            return
        }

        isLoadingTree = true
        rootNode = nil
        visibleRows = []
        totalEntryCount = 0
        expandedPaths = []
        activeRowPath = nil
        previewedNode = nil
        previewPayload = .idle

        let scanner = store.scanner
        let expectedSkillID = skill.id

        treeLoadTask = Task.detached(priority: .userInitiated) {
            let tree = scanner.buildFileTree(at: sourceURL)
            let totalCount = Self.countEntries(in: tree)
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard skill.id == expectedSkillID else { return }
                rootNode = tree
                totalEntryCount = totalCount
                isLoadingTree = false
                rebuildVisibleRows()

                if let initial = tree.children?.first(where: { $0.name == "SKILL.md" })
                    ?? tree.children?.first(where: { !$0.isDirectory }) {
                    activeRowPath = initial.relativePath
                    openFilePreview(initial)
                }
            }
        }
    }

    private func openFilePreview(_ node: SkillFileNode) {
        if previewedNode?.relativePath == node.relativePath,
           previewPayload != .idle,
           previewPayload != .loading {
            return
        }

        fileLoadTask?.cancel()
        previewedNode = node

        if node.isEscapingSymlink {
            previewPayload = .escapingSymlink
            return
        }
        if node.isDirectory {
            previewPayload = .directory(itemCount: node.children?.count ?? 0)
            return
        }

        let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "tiff", "heic", "icns"]
        let ext = node.url.pathExtension.lowercased()
        let isImage = imageExts.contains(ext)

        if isImage && node.sizeBytes > Self.maxInlineImageBytes {
            previewPayload = .tooLargeOrBinary
            return
        }
        if !isImage && node.sizeBytes > Self.maxInlineBytes {
            previewPayload = .tooLargeOrBinary
            return
        }

        previewPayload = .loading
        let targetURL = node.url
        let targetPath = node.relativePath

        fileLoadTask = Task.detached(priority: .userInitiated) {
            enum RawLoadOutcome: Sendable {
                case imageData(Data)
                case text(raw: String, lines: [String])
                case tooLargeOrBinary
            }

            let outcome: RawLoadOutcome
            if isImage {
                if let data = try? Data(contentsOf: targetURL), !data.isEmpty {
                    outcome = .imageData(data)
                } else {
                    outcome = .tooLargeOrBinary
                }
            } else if let data = try? Data(contentsOf: targetURL) {
                if data.prefix(4096).contains(0) {
                    outcome = .tooLargeOrBinary
                } else if let str = String(data: data, encoding: .utf8) {
                    let normalized = str.replacingOccurrences(of: "\r\n", with: "\n")
                    let lines = normalized.components(separatedBy: "\n")
                    outcome = .text(raw: str, lines: lines)
                } else {
                    outcome = .tooLargeOrBinary
                }
            } else {
                outcome = .tooLargeOrBinary
            }

            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard previewedNode?.relativePath == targetPath else { return }
                switch outcome {
                case .imageData(let data):
                    if let img = NSImage(data: data) {
                        previewPayload = .image(img)
                    } else {
                        previewPayload = .tooLargeOrBinary
                    }
                case .text(let raw, let lines):
                    previewPayload = .text(raw: raw, lines: lines)
                case .tooLargeOrBinary:
                    previewPayload = .tooLargeOrBinary
                }
            }
        }
    }
}

// MARK: - Supporting Models

private struct FlattenedTreeRow: Identifiable, Equatable {
    let id: String
    let node: SkillFileNode
    let depth: Int
    let parentPath: String?
    let isExpanded: Bool
    let childCount: Int
    let formattedSize: String
}

private enum LoadedFilePreview: Equatable {
    case idle
    case loading
    case escapingSymlink
    case directory(itemCount: Int)
    case image(NSImage)
    case text(raw: String, lines: [String])
    case tooLargeOrBinary

    static func == (lhs: LoadedFilePreview, rhs: LoadedFilePreview) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle), (.loading, .loading), (.escapingSymlink, .escapingSymlink), (.tooLargeOrBinary, .tooLargeOrBinary):
            return true
        case (.directory(let a), .directory(let b)):
            return a == b
        case (.image(let a), .image(let b)):
            return a === b
        case (.text(let rawA, _), .text(let rawB, _)):
            return rawA == rawB
        default:
            return false
        }
    }
}

// MARK: - Accessible Full-Row Tree Item

private struct FileTreeRowView: View {
    let row: FlattenedTreeRow
    let isActive: Bool
    let isPreviewed: Bool
    let onTap: () -> Void

    @State private var isHovered: Bool = false

    private var node: SkillFileNode { row.node }

    private var rowBackground: Color {
        if isPreviewed {
            return DesignTokens.selectedBg
        }
        if isActive && node.isDirectory {
            return isHovered ? DesignTokens.surfaceElevated : DesignTokens.surfaceHover
        }
        if isHovered {
            return DesignTokens.surfaceHover
        }
        return Color.clear
    }

    private var rowBorder: Color {
        if isPreviewed {
            return DesignTokens.selectedBorder.opacity(0.8)
        }
        if isActive && node.isDirectory {
            return DesignTokens.borderStrong.opacity(0.85)
        }
        if isHovered {
            return DesignTokens.borderSubtle
        }
        return Color.clear
    }

    private var labelColor: Color {
        if isPreviewed || isHovered || (isActive && node.isDirectory) {
            return .primary
        }
        return node.name == "SKILL.md" ? .primary.opacity(0.92) : .secondary
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                // Subtle indent guide rails for deep folders
                if row.depth > 0 {
                    HStack(spacing: 0) {
                        ForEach(0..<row.depth, id: \.self) { _ in
                            HStack(spacing: 0) {
                                Spacer().frame(width: 6)
                                Rectangle()
                                    .fill(DesignTokens.borderSubtle)
                                    .frame(width: 1, height: 28)
                                Spacer().frame(width: 7)
                            }
                            .frame(width: 14, height: 28)
                        }
                    }
                }

                if node.isDirectory {
                    Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(isHovered || isActive ? .primary : .secondary)
                        .frame(width: 12, height: 12)
                } else {
                    Spacer().frame(width: 12)
                }

                Image(systemName: iconName)
                    .font(.system(size: 12.5))
                    .foregroundStyle(iconColor)
                    .frame(width: 15)

                Text(node.name)
                    .font(.system(size: 12.5, weight: (isPreviewed || node.name == "SKILL.md") ? .semibold : .regular))
                    .foregroundStyle(labelColor)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 6)

                if node.isEscapingSymlink {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(DesignTokens.statusError)
                } else if node.isExecutable {
                    Text("exec")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(DesignTokens.statusDrifted.opacity(0.18), in: RoundedRectangle(cornerRadius: 3))
                        .foregroundStyle(DesignTokens.statusDriftedText)
                } else if node.isDirectory {
                    Text(row.formattedSize)
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(isHovered ? .secondary : .tertiary)
                } else {
                    Text(row.formattedSize)
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(isPreviewed || isHovered ? .secondary : .tertiary)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 8)
            .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28, alignment: .leading)
            .background(rowBackground, in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(rowBorder, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .help(node.isEscapingSymlink ? "Symlink escapes skill directory: \(node.relativePath)" : node.relativePath)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            node.isDirectory
                ? "\(node.name), folder, \(row.childCount) items"
                : "\(node.name), \(row.formattedSize)"
        )
        .accessibilityValue(
            node.isDirectory
                ? (row.isExpanded ? "Expanded" : "Collapsed")
                : (isPreviewed ? "Selected" : "")
        )
        .accessibilityAddTraits(isPreviewed ? [.isButton, .isSelected] : [.isButton])
    }

    private var iconName: String {
        if node.isDirectory { return "folder.fill" }
        if node.isEscapingSymlink { return "link.badge.plus" }
        if node.isSymlink { return "link" }
        if node.isSensitive { return "key.fill" }
        if node.name == "SKILL.md" { return "doc.richtext" }
        if node.isExecutable { return "terminal" }
        return "doc.text"
    }

    private var iconColor: Color {
        if node.isEscapingSymlink || node.isSensitive { return DesignTokens.statusError }
        if node.isDirectory { return DesignTokens.accentPrimary.opacity(0.9) }
        if node.isExecutable { return DesignTokens.statusDrifted }
        if isPreviewed { return .primary }
        return .secondary
    }
}

// MARK: - Isolated Right Pane: Preview (Does not re-render on tree expand/collapse)

private struct FilePreviewPane: View {
    let node: SkillFileNode?
    let payload: LoadedFilePreview
    @Binding var markdownMode: FilesTreeTab.MarkdownPreviewMode
    let onCopyText: (String, String) -> Void
    let onOpenInEditor: (URL) -> Void
    let onQuickLook: (URL) -> Void

    var body: some View {
        if let node {
            VStack(spacing: 0) {
                previewHeader(for: node)
                Divider().overlay(DesignTokens.borderSubtle)
                previewContent(for: node)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(DesignTokens.surfaceCard)
            }
        } else {
            ContentUnavailableView(
                "Select a File",
                systemImage: "doc.text",
                description: Text("Choose any file in the tree to preview or press Space for Quick Look.")
            )
            .background(DesignTokens.surfaceCard)
        }
    }

    private func previewHeader(for node: SkillFileNode) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(node.relativePath)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if node.isExecutable {
                        Text("exec")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(DesignTokens.statusDrifted.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(DesignTokens.statusDriftedText)
                    }
                    if node.isSensitive {
                        Text("secret")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(DesignTokens.statusError.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(DesignTokens.statusErrorText)
                    }
                }
                Text(DesignTokens.formatBytes(node.sizeBytes))
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }

            Spacer()

            if node.url.pathExtension.lowercased() == "md" {
                HStack(spacing: 2) {
                    ForEach(FilesTreeTab.MarkdownPreviewMode.allCases, id: \.self) { mode in
                        let active = markdownMode == mode
                        Button {
                            markdownMode = mode
                        } label: {
                            Text(mode.rawValue)
                                .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                                .padding(.horizontal, 10)
                                .frame(minHeight: 24)
                                .background(active ? DesignTokens.accentPrimary : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                                .foregroundStyle(active ? .white : .secondary)
                                .contentShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(active ? [.isButton, .isSelected] : [.isButton])
                    }
                }
                .padding(2)
                .background(DesignTokens.surfaceInput, in: RoundedRectangle(cornerRadius: 6.5))
                .overlay(RoundedRectangle(cornerRadius: 6.5).stroke(DesignTokens.borderStrong, lineWidth: 1))
            }

            if case .text(let raw, _) = payload {
                Button {
                    onCopyText(raw, node.name)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11.5))
                        .frame(width: 26, height: 24)
                        .background(DesignTokens.surfaceInput, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Copy file contents")
                .accessibilityLabel("Copy file contents")
            }

            if !node.isDirectory && !node.isEscapingSymlink {
                Button {
                    onOpenInEditor(node.url)
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 11.5))
                        .frame(width: 26, height: 24)
                        .background(DesignTokens.surfaceInput, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open in Editor")
                .accessibilityLabel("Open in Editor")

                Button {
                    onQuickLook(node.url)
                } label: {
                    Image(systemName: "eye")
                        .font(.system(size: 11.5))
                        .frame(width: 26, height: 24)
                        .background(DesignTokens.surfaceInput, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Quick Look (Space)")
                .accessibilityLabel("Quick Look")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(DesignTokens.surfaceElevated)
    }

    @ViewBuilder
    private func previewContent(for node: SkillFileNode) -> some View {
        switch payload {
        case .escapingSymlink:
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.largeTitle)
                    .foregroundStyle(DesignTokens.statusError)
                Text("Escaping Symlink Blocked")
                    .font(.headline)
                Text("'\(node.relativePath)' points outside this skill's directory. Preview and Quick Look are disabled for security.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            .padding(24)

        case .directory(let itemCount):
            ContentUnavailableView(
                node.name,
                systemImage: "folder",
                description: Text("\(itemCount) item(s) inside this directory.")
            )

        case .image(let image):
            ScrollView([.vertical, .horizontal]) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 720, maxHeight: 540)
                    .padding(20)
            }

        case .tooLargeOrBinary:
            VStack(spacing: 12) {
                Image(systemName: "doc.zipper")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text(node.name)
                    .font(.headline)
                Text("Binary file or exceeds 512 KB inline preview limit (\(DesignTokens.formatBytes(node.sizeBytes))).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    onQuickLook(node.url)
                } label: {
                    Label("Preview with Quick Look", systemImage: "eye")
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(24)

        case .text(let raw, let lines):
            if node.url.pathExtension.lowercased() == "md" && markdownMode == .rendered {
                ScrollView {
                    MarkdownSafeText(markdown: raw, stripFrontmatter: true)
                        .equatable()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(18)
                }
            } else {
                LineNumberedCodeView(lines: lines)
            }

        case .idle, .loading:
            ProgressView()
        }
    }
}

private struct LineNumberedCodeView: View {
    let lines: [String]

    var body: some View {
        GeometryReader { geo in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                        HStack(alignment: .top, spacing: 12) {
                            Text("\(idx + 1)")
                                .font(.system(size: 11, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                                .frame(width: 38, alignment: .trailing)
                            Text(line.isEmpty ? " " : line)
                                .font(.system(size: 11.5, design: .monospaced))
                                .fixedSize(horizontal: true, vertical: false)
                                .textSelection(.enabled)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 1.5)
                    }
                }
                .padding(.vertical, 10)
                .frame(minWidth: geo.size.width, alignment: .leading)
            }
        }
        .background(DesignTokens.surfaceWindow)
    }
}
