import SwiftUI
import SkillXCore

/// Per-project configuration sheet for overriding Mount Mode, `.git/info/exclude`,
/// Intra-Project Sync Mode, and project-relative agent roots.
struct ProjectSettingsSheet: View {
    @Bindable var store: AppStore
    let workspace: ProjectWorkspace
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var mountMode: ProjectMountMode
    @State private var autoGitExclude: Bool
    @State private var syncMode: ProjectSyncMode
    @State private var agentTargets: [ProjectAgentTarget]
    @State private var validationError: String?

    init(store: AppStore, workspace: ProjectWorkspace) {
        self.store = store
        self.workspace = workspace
        _name = State(initialValue: workspace.name)
        _mountMode = State(initialValue: workspace.effectiveMountMode(defaults: store.settings))
        _autoGitExclude = State(initialValue: workspace.effectiveAutoGitExclude(defaults: store.settings))
        _syncMode = State(initialValue: workspace.effectiveSyncMode(defaults: store.settings))
        _agentTargets = State(initialValue: workspace.agentTargets)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Project Settings — \(workspace.name)")
                    .font(.headline)
                Text(DesignTokens.shortenHomePath(workspace.rootPath))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("DISPLAY NAME")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                TextField("Project Name", text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("DEFAULT MOUNT MODE (LIBRARY → PROJECT)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Picker("Mount Mode", selection: $mountMode) {
                    ForEach(ProjectMountMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Toggle("Auto-manage .git/info/exclude for Personal Symlinks (worktree-safe)", isOn: $autoGitExclude)
                    .font(.system(size: 12))
                    .padding(.top, 2)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("DEFAULT INTRA-PROJECT SYNC MODE")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Picker("Sync Mode", selection: $syncMode) {
                    ForEach(ProjectSyncMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("PROJECT AGENT DIRECTORIES")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                List {
                    ForEach($agentTargets) { $target in
                        HStack(spacing: 8) {
                            Toggle("", isOn: $target.isEnabled)
                                .labelsHidden()
                                .toggleStyle(.checkbox)
                            AgentIconView(agentId: target.id, size: 15)
                            Text(target.displayName)
                                .font(.system(size: 12, weight: .medium))
                                .frame(width: 125, alignment: .leading)
                            TextField("Relative path", text: $target.relativeSkillsPath)
                                .textFieldStyle(.plain)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listStyle(.bordered)
                .frame(height: 170)
            }

            if let validationError {
                Label(validationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.statusError)
            }

            HStack {
                Button("Remove Project", role: .destructive) {
                    store.removeProject(workspace)
                    dismiss()
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save & Apply") {
                    save()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private func save() {
        var cleanedTargets = agentTargets
        var validatedLowerPaths: [String] = []
        for idx in cleanedTargets.indices {
            do {
                let valid = try RootPathValidator.validateProjectRelativeSkillsPath(cleanedTargets[idx].relativeSkillsPath)
                let lower = valid.lowercased()
                for existing in validatedLowerPaths {
                    if lower == existing || lower.hasPrefix(existing + "/") || existing.hasPrefix(lower + "/") {
                        validationError = "Project relative path '\(valid)' overlaps with '\(existing)'."
                        return
                    }
                }
                validatedLowerPaths.append(lower)
                cleanedTargets[idx].relativeSkillsPath = valid
            } catch {
                validationError = "\(cleanedTargets[idx].displayName): \(error.localizedDescription)"
                return
            }
        }

        var updated = workspace
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.name = trimmedName.isEmpty ? workspace.name : trimmedName
        // Preserve `nil` inheritance from Global defaults unless explicitly overridden (Review #13)
        if workspace.mountModeOverride != nil || mountMode != store.settings.defaultProjectMountMode {
            updated.mountModeOverride = mountMode
        }
        if workspace.autoGitExcludeOverride != nil || autoGitExclude != store.settings.defaultProjectAutoGitExclude {
            updated.autoGitExcludeOverride = autoGitExclude
        }
        if workspace.syncModeOverride != nil || syncMode != store.settings.defaultProjectSyncMode {
            updated.syncModeOverride = syncMode
        }
        updated.agentTargets = cleanedTargets
        store.updateProject(updated)
        dismiss()
    }
}
