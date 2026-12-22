import SwiftUI
import SkillXCore

/// Dry-Run preview sheet for mounting a `~/.skillx/library/<skill>` into the active project
/// with configurable `ProjectMountMode` (`Personal Symlink + .git/info/exclude` vs `Install Copy`).
struct MountToProjectSheet: View {
    @Bindable var store: AppStore
    let context: MountToProjectContext
    @Environment(\.dismiss) private var dismiss

    @State private var selectedMode: ProjectMountMode
    @State private var autoGitExclude: Bool
    @State private var selectedAgentIds: Set<String>
    @State private var plan: DryRunPlan?
    @State private var planError: String?
    @State private var isPlanning: Bool = false

    init(store: AppStore, context: MountToProjectContext) {
        self.store = store
        self.context = context
        _selectedMode = State(initialValue: context.initialMode)
        _autoGitExclude = State(initialValue: context.initialAutoGitExclude)
        _selectedAgentIds = State(initialValue: context.initialSelectedAgentIds)
    }

    private var eligibleTargets: [ProjectAgentTarget] {
        context.workspace.agentTargets.filter { target in
            guard target.isEnabled else { return false }
            return selectedMode == .repoCopy || target.supportsSymlinkMount
        }
    }

    private var planTaskKey: String {
        "\(selectedMode.rawValue)|\(autoGitExclude)|\(selectedAgentIds.sorted().joined(separator: ","))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Mount '\(context.skillName.rawValue)' into \(context.workspace.name)")
                    .font(.headline)
                Text("Choose how this Global Library skill should be materialized inside \(DesignTokens.shortenHomePath(context.workspace.rootPath)).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            // Mode Picker (Configurable)
            VStack(alignment: .leading, spacing: 6) {
                Text("MOUNT MODE")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                Picker("Mount Mode", selection: $selectedMode) {
                    ForEach(ProjectMountMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: selectedMode) { _, _ in
                    let allowed = Set(eligibleTargets.map(\.id))
                    selectedAgentIds = selectedAgentIds.intersection(allowed)
                }

                Text(selectedMode == .personalSymlink
                     ? "Live-linked to ~/.skillx/library/\(context.skillName.rawValue). Keeps updates in sync on this machine."
                     : "Copies standalone dereferenced files into the project repo — safe to commit and share with teammates / CI.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)

                if selectedMode == .personalSymlink && store.isCurrentProjectGitRepo {
                    Toggle("Automatically add mount paths to .git/info/exclude (never modifies team .gitignore)", isOn: $autoGitExclude)
                        .font(.system(size: 12))
                        .padding(.top, 2)
                }
            }

            // Target Project Agents
            VStack(alignment: .leading, spacing: 6) {
                Text("TARGET PROJECT AGENT DIRECTORIES")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 6) {
                    ForEach(eligibleTargets) { target in
                        Toggle(isOn: Binding<Bool>(
                            get: { selectedAgentIds.contains(target.id) },
                            set: { checked in
                                if checked { selectedAgentIds.insert(target.id) }
                                else { selectedAgentIds.remove(target.id) }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(target.displayName)
                                    .font(.system(size: 12.5, weight: .medium))
                                Text(target.relativeSkillsPath)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
                .padding(10)
                .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 8))
            }

            // Dry-Run Plan
            VStack(alignment: .leading, spacing: 6) {
                Text("DRY-RUN FILESYSTEM PLAN")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                if selectedAgentIds.isEmpty {
                    Text("Select at least one target project agent directory.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(10)
                } else if isPlanning {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Verifying project lockfiles & computing Dry-Run plan…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                } else if let planError {
                    Label(planError, systemImage: "xmark.octagon.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(DesignTokens.statusError)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DesignTokens.statusError.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                } else if let plan {
                    if plan.hasSecretWarning {
                        SecretWarningBanner(
                            sensitiveFiles: plan.sensitiveFiles,
                            customDetail: "Contains \(plan.sensitiveFiles.joined(separator: ", ")). Copying these files into your project repository could expose credentials if committed to Git."
                        )
                    }
                    DryRunStepsListView(steps: plan.steps)
                }
            }

            // Footer
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Button {
                    guard let plan else { return }
                    Task {
                        let ok = await store.executeMountToProject(plan, workspace: context.workspace)
                        if ok { dismiss() }
                    }
                } label: {
                    if store.isExecutingMutation {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Confirm & Mount (\(selectedAgentIds.count))")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedAgentIds.isEmpty || plan == nil || planError != nil || isPlanning || store.isExecutingMutation)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(20)
        .frame(width: 600)
        .task(id: planTaskKey) {
            await recomputePlanAsync()
        }
    }

    private func recomputePlanAsync() async {
        guard !selectedAgentIds.isEmpty else {
            plan = nil
            planError = nil
            return
        }
        isPlanning = true
        let pathsCopy = store.paths
        let skillName = context.skillName
        let ws = context.workspace
        let targetIds = Array(selectedAgentIds).sorted()
        let mode = selectedMode
        let exclude = autoGitExclude

        let result: Result<DryRunPlan, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let op = ProjectMountOperation(paths: pathsCopy)
                let built = try op.planMount(
                    skillName: skillName,
                    workspace: ws,
                    targetAgentIds: targetIds,
                    mode: mode,
                    autoGitExclude: exclude
                )
                return .success(built)
            } catch {
                return .failure(error)
            }
        }.value

        guard !Task.isCancelled else { return }
        switch result {
        case .success(let built):
            plan = built
            planError = nil
        case .failure(let err):
            plan = nil
            planError = err.localizedDescription
        }
        isPlanning = false
    }
}
