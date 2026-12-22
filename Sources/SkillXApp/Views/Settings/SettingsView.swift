import SwiftUI
import SkillXCore

/// Settings window (`⌘,`) with `RootPathValidator` enforcement, explicit editor bundle IDs,
/// and dynamic `FSEventsWatcher.updateWatchedPaths(_:)` rebinding (Red-Team F1/F10/F12).
struct SettingsView: View {
    @Bindable var store: AppStore

    @State private var draftTargets: [AgentTarget] = []
    @State private var draftEditorBundleID: String = EditorAppOption.fallbackBundleID
    @State private var draftProjectMountMode: ProjectMountMode = .personalSymlink
    @State private var draftProjectAutoGitExclude: Bool = true
    @State private var draftProjectSyncMode: ProjectSyncMode = .relativeSymlink
    @State private var newCustomName: String = ""
    @State private var newCustomPath: String = ""
    @State private var validationError: String?
    @State private var configuringProject: ProjectWorkspace?

    var body: some View {
        TabView {
            agentsTab
                .tabItem {
                    Label("Agents & Roots", systemImage: "folder.badge.gearshape")
                }

            projectsTab
                .tabItem {
                    Label("Projects", systemImage: "folder.badge.plus")
                }

            generalTab
                .tabItem {
                    Label("General & Security", systemImage: "gearshape")
                }
        }
        .frame(width: 620, height: 480)
        .sheet(item: $configuringProject) { ws in
            ProjectSettingsSheet(store: store, workspace: ws)
        }
        .onAppear {
            draftTargets = store.settings.targets
            draftEditorBundleID = store.settings.defaultEditorBundleID
            draftProjectMountMode = store.settings.defaultProjectMountMode
            draftProjectAutoGitExclude = store.settings.defaultProjectAutoGitExclude
            draftProjectSyncMode = store.settings.defaultProjectSyncMode
        }
    }

    // MARK: - Agents & Custom Directories Tab

    private var agentsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Enable or customize global agent skill directories. System paths, credential directories (~/.ssh, ~/.aws), ~/.agentkit, ~/.skillx, and overlapping roots are blocked automatically.")
                .font(.caption)
                .foregroundStyle(.secondary)

            List {
                ForEach($draftTargets) { $target in
                    HStack(spacing: 10) {
                        Toggle("", isOn: $target.isEnabled)
                            .labelsHidden()
                            .toggleStyle(.checkbox)

                        AgentIconView(agentId: target.id, size: 16)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(target.displayName)
                                    .font(.system(size: 12.5, weight: .medium))
                                if target.isCustom {
                                    Text("Custom")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            TextField("Path", text: $target.skillsPath)
                                .textFieldStyle(.plain)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        if target.isCustom {
                            Button(role: .destructive) {
                                draftTargets.removeAll { $0.id == target.id }
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove custom directory")
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
            .listStyle(.bordered)

            // Add Custom Directory row
            VStack(alignment: .leading, spacing: 6) {
                Text("ADD CUSTOM SKILL DIRECTORY")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    TextField("Display Name", text: $newCustomName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 150)
                    TextField("~/path/to/skills", text: $newCustomPath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    Button("Add") {
                        addCustomTarget()
                    }
                    .disabled(newCustomName.trimmingCharacters(in: .whitespaces).isEmpty || newCustomPath.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }

            if let validationError {
                Label(validationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.statusError)
            }

            HStack {
                Button("Reset Defaults") {
                    draftTargets = AgentTarget.defaultRegistry()
                    validationError = nil
                }
                Spacer()
                Button("Save & Apply") {
                    saveAllSettings()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
    }

    // MARK: - Projects & Defaults Tab

    private var projectsTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text("DEFAULT PROJECT POLICIES (OVERRIDABLE PER PROJECT)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                HStack {
                    Text("Mount from Library:")
                        .font(.system(size: 12))
                        .frame(width: 145, alignment: .leading)
                    Picker("", selection: $draftProjectMountMode) {
                        ForEach(ProjectMountMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                Toggle("Automatically add Personal Symlinks to <gitCommonDir>/info/exclude (worktree-safe)", isOn: $draftProjectAutoGitExclude)
                    .font(.system(size: 12))

                HStack {
                    Text("Intra-Project Sync:")
                        .font(.system(size: 12))
                        .frame(width: 145, alignment: .leading)
                    Picker("", selection: $draftProjectSyncMode) {
                        ForEach(ProjectSyncMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }
            .padding(12)
            .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 8))

            HStack {
                Text("REGISTERED PROJECTS (\(store.projectsFile.projects.count))")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("+ Add Project…") {
                    store.presentAddProjectPanel()
                }
                .controlSize(.small)
            }

            if store.projectsFile.projects.isEmpty {
                Text("No projects registered yet. Click '+ Add Project…' or drag a repository folder onto the SkillX sidebar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 8))
            } else {
                List {
                    ForEach(store.projectsFile.projects) { project in
                        HStack(spacing: 10) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(DesignTokens.projectScope)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(project.name)
                                    .font(.system(size: 12.5, weight: .semibold))
                                Text(DesignTokens.shortenHomePath(project.rootPath))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button("Configure…") {
                                configuringProject = project
                            }
                            .controlSize(.small)
                            Button(role: .destructive) {
                                store.removeProject(project)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove project from SkillX (files on disk are untouched)")
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.bordered)
            }

            HStack {
                Spacer()
                Button("Save Project Defaults") {
                    saveAllSettings()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
    }

    // MARK: - General & Security Tab

    private var generalTab: some View {
        Form {
            Section("Default Text Editor") {
                Picker("Open SKILL.md & scripts with:", selection: $draftEditorBundleID) {
                    ForEach(EditorAppOption.presets) { option in
                        Text("\(option.displayName) (\(option.id))").tag(option.id)
                    }
                }
                Text("SkillX always opens files using an explicit text-editor bundle ID—never raw Finder execution—so bundled scripts cannot run accidentally.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("SkillX Canonical Store") {
                HStack {
                    Text(DesignTokens.shortenHomePath(store.paths.libraryDirectory.path))
                        .font(.system(size: 12, design: .monospaced))
                    Spacer()
                    Button("Reveal in Finder") {
                        try? store.paths.ensureDirectories()
                        store.revealInFinder(url: store.paths.libraryDirectory)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Label("Private Backup & Secret Hygiene", systemImage: "lock.shield")
                        .font(.system(size: 12, weight: .semibold))
                    Text("~/.skillx/ and its subfolders use POSIX 0700 permissions and a hardened .gitignore blocking .env*, *.pem, *.key, and *.sqlite from Git history. If you manually add a Git remote to ~/.skillx/library/, always use a private repository.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }

            HStack {
                Spacer()
                Button("Save General Settings") {
                    saveAllSettings()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .formStyle(.grouped)
        .padding(12)
    }

    // MARK: - Validation & Save

    private func addCustomTarget() {
        let name = newCustomName.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = newCustomPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let validator = store.paths.rootValidator
        let existingPaths = draftTargets.map(\.skillsPath)

        do {
            _ = try validator.validate(rawPath: path, againstExisting: existingPaths)
            let slug = name.lowercased()
                .replacingOccurrences(of: " ", with: "-")
                .filter { $0.isLetter || $0.isNumber || $0 == "-" }
            let id = "custom-\(slug.isEmpty ? UUID().uuidString.prefix(6) : Substring(slug))-\(UUID().uuidString.prefix(4))"
            draftTargets.append(AgentTarget(
                id: id,
                displayName: name,
                skillsPath: path,
                supportsSymlinkMount: true,
                isEnabled: true,
                isCustom: true
            ))
            newCustomName = ""
            newCustomPath = ""
            validationError = nil
        } catch {
            validationError = error.localizedDescription
        }
    }

    private func saveAllSettings() {
        let validator = store.paths.rootValidator
        var validatedPaths: [String] = []

        for target in draftTargets {
            do {
                _ = try validator.validate(rawPath: target.skillsPath, againstExisting: validatedPaths)
                validatedPaths.append(target.skillsPath)
            } catch {
                validationError = "\(target.displayName): \(error.localizedDescription)"
                return
            }
        }

        validationError = nil
        let updated = SkillXSettings(
            schemaVersion: 2,
            targets: draftTargets,
            defaultEditorBundleID: draftEditorBundleID,
            defaultProjectMountMode: draftProjectMountMode,
            defaultProjectAutoGitExclude: draftProjectAutoGitExclude,
            defaultProjectSyncMode: draftProjectSyncMode
        )
        store.updateSettings(updated)
    }
}
