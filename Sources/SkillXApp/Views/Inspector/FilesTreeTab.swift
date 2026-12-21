import SwiftUI
import AppKit
import QuickLook
import SkillXCore

/// Tab 3: Lazy collapsible directory tree + inline file preview + SwiftUI native Quick Look.
struct FilesTreeTab: View {
    @Bindable var store: AppStore
    let skill: SkillRecord

    @State private var rootNode: SkillFileNode?
    @State private var selectedNode: SkillFileNode?
    @State private var expandedPaths: Set<String> = [""]
    @State private var markdownMode: MarkdownPreviewMode = .rendered
    @State private var quickLookURL: URL?
    @State private var loadedText: String?
    @State private var loadedImage: NSImage?
    @State private var isTooLargeOrBinary: Bool = false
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
                .frame(minWidth: 215, idealWidth: 238, maxWidth: 320)
            previewPane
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
        }
    }

    // MARK: - Left Pane: Collapsible Directory Tree

    private var treePane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("FILES")
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(.tertiary)
                Spacer()
                if let root = rootNode {
                    Text(root.name + "/")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(DesignTokens.surfaceElevated)

            Divider().overlay(DesignTokens.borderSubtle)

            if let root = rootNode, let children = root.children, !children.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(children) { node in
                            FileTreeNodeRow(
                                node: node,
                                depth: 0,
                                selectedPath: selectedNode?.relativePath,
                                expandedPaths: $expandedPaths,
                                onSelect: { picked in
                                    isTreeFocused = true
                                    selectNode(picked)
                                }
                            )
                        }
                    }
                    .padding(6)
                }
                .focusable()
                .focusEffectDisabled()
                .focused($isTreeFocused)
                .onKeyPress(.space) {
                    guard isTreeFocused,
                          let node = selectedNode,
                          !node.isDirectory,
                          !node.isEscapingSymlink else {
                        return .ignored
                    }
                    quickLookURL = (quickLookURL == node.url) ? nil : node.url
                    return .handled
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

    // MARK: - Right Pane: Inline Preview

    @ViewBuilder
    private var previewPane: some View {
        if let node = selectedNode {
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
                    ForEach(MarkdownPreviewMode.allCases, id: \.self) { mode in
                        let active = markdownMode == mode
                        Button {
                            markdownMode = mode
                        } label: {
                            Text(mode.rawValue)
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3.5)
                                .background(active ? DesignTokens.surfaceCard : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                                .foregroundStyle(active ? .primary : .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(DesignTokens.surfaceInput, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(DesignTokens.borderSubtle, lineWidth: 1))
            }

            if let text = loadedText {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    store.showToast(title: "Copied '\(node.name)' to clipboard")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11.5))
                        .frame(width: 26, height: 24)
                        .background(DesignTokens.surfaceInput, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .help("Copy file contents")
                .accessibilityLabel("Copy file contents")
            }

            if !node.isDirectory && !node.isEscapingSymlink {
                Button {
                    store.openInEditor(url: node.url)
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 11.5))
                        .frame(width: 26, height: 24)
                        .background(DesignTokens.surfaceInput, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .help("Open in Editor")
                .accessibilityLabel("Open in Editor")

                Button {
                    quickLookURL = node.url
                } label: {
                    Image(systemName: "eye")
                        .font(.system(size: 11.5))
                        .frame(width: 26, height: 24)
                        .background(DesignTokens.surfaceInput, in: RoundedRectangle(cornerRadius: 5))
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
        if node.isEscapingSymlink {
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
        } else if node.isDirectory {
            ContentUnavailableView(
                node.name,
                systemImage: "folder",
                description: Text("\(node.children?.count ?? 0) item(s) inside this directory.")
            )
        } else if let image = loadedImage {
            ScrollView([.vertical, .horizontal]) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 720, maxHeight: 540)
                    .padding(20)
            }
        } else if isTooLargeOrBinary {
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
                    quickLookURL = node.url
                } label: {
                    Label("Preview with Quick Look", systemImage: "eye")
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(24)
        } else if let text = loadedText {
            if node.url.pathExtension.lowercased() == "md" && markdownMode == .rendered {
                ScrollView {
                    MarkdownSafeText(markdown: text, stripFrontmatter: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(18)
                }
            } else {
                LineNumberedCodeView(text: text)
            }
        } else {
            ProgressView()
        }
    }

    // MARK: - Loading

    private func loadTree() {
        guard let sourceURL = skill.primarySourceURL else {
            rootNode = nil
            selectedNode = nil
            return
        }
        let tree = store.scanner.buildFileTree(at: sourceURL)
        rootNode = tree
        expandedPaths = [""]
        if let skillMD = tree.children?.first(where: { $0.name == "SKILL.md" }) ?? tree.children?.first(where: { !$0.isDirectory }) {
            selectNode(skillMD)
        } else {
            selectedNode = nil
        }
    }

    private func selectNode(_ node: SkillFileNode) {
        selectedNode = node
        loadedText = nil
        loadedImage = nil
        isTooLargeOrBinary = false

        guard !node.isDirectory, !node.isEscapingSymlink else { return }

        let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "tiff", "heic", "icns"]
        let ext = node.url.pathExtension.lowercased()
        if imageExts.contains(ext) {
            if node.sizeBytes <= Self.maxInlineImageBytes,
               let img = NSImage(contentsOf: node.url) {
                loadedImage = img
            } else {
                isTooLargeOrBinary = true
            }
            return
        }

        if node.sizeBytes > Self.maxInlineBytes {
            isTooLargeOrBinary = true
            return
        }

        guard let data = try? Data(contentsOf: node.url) else {
            isTooLargeOrBinary = true
            return
        }

        if data.prefix(4096).contains(0) {
            isTooLargeOrBinary = true
            return
        }

        if let str = String(data: data, encoding: .utf8) {
            loadedText = str
        } else {
            isTooLargeOrBinary = true
        }
    }
}

private struct FileTreeNodeRow: View {
    let node: SkillFileNode
    let depth: Int
    let selectedPath: String?
    @Binding var expandedPaths: Set<String>
    let onSelect: (SkillFileNode) -> Void

    var body: some View {
        if node.isDirectory {
            let isExpanded = expandedPaths.contains(node.relativePath)
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    if isExpanded {
                        expandedPaths.remove(node.relativePath)
                    } else {
                        expandedPaths.insert(node.relativePath)
                    }
                    onSelect(node)
                } label: {
                    rowContent(isExpanded: isExpanded)
                }
                .buttonStyle(.plain)

                if isExpanded, let children = node.children {
                    ForEach(children) { child in
                        FileTreeNodeRow(
                            node: child,
                            depth: depth + 1,
                            selectedPath: selectedPath,
                            expandedPaths: $expandedPaths,
                            onSelect: onSelect
                        )
                    }
                }
            }
        } else {
            Button {
                onSelect(node)
            } label: {
                rowContent(isExpanded: false)
            }
            .buttonStyle(.plain)
        }
    }

    private func rowContent(isExpanded: Bool) -> some View {
        let isSelected = selectedPath == node.relativePath
        return HStack(spacing: 5) {
            if node.isDirectory {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 10)
            } else {
                Spacer().frame(width: 10)
            }

            Image(systemName: iconName)
                .font(.system(size: 12))
                .foregroundStyle(iconColor)
                .frame(width: 14)

            Text(node.name)
                .font(.system(size: 12, weight: node.name == "SKILL.md" ? .semibold : .regular))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            if node.isEscapingSymlink {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(DesignTokens.statusError)
                    .help("Symlink escapes skill directory")
            } else if node.isExecutable {
                Text("exec")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(DesignTokens.statusDrifted.opacity(0.18), in: RoundedRectangle(cornerRadius: 3))
                    .foregroundStyle(DesignTokens.statusDriftedText)
            } else if !node.isDirectory {
                Text(DesignTokens.formatBytes(node.sizeBytes))
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, CGFloat(depth * 14) + 6)
        .padding(.trailing, 8)
        .padding(.vertical, 4.5)
        .background(
            isSelected ? DesignTokens.selectedBg : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isSelected ? DesignTokens.selectedBorder.opacity(0.7) : Color.clear, lineWidth: 1)
        )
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
        if node.isDirectory { return DesignTokens.accentPrimary.opacity(0.85) }
        if node.isExecutable { return DesignTokens.statusDrifted }
        return .secondary
    }
}

private struct LineNumberedCodeView: View {
    let text: String

    var body: some View {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                    HStack(alignment: .top, spacing: 10) {
                        Text("\(idx + 1)")
                            .font(.system(size: 11, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                            .frame(width: 38, alignment: .trailing)
                        Text(line)
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 1.5)
                }
            }
            .padding(.vertical, 8)
        }
        .background(DesignTokens.surfaceWindow)
    }
}
