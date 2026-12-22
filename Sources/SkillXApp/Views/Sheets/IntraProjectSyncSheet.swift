import SwiftUI
import SkillXCore

/// Dry-Run preview sheet for syncing a skill across agent directories inside the same project
/// using configurable `ProjectSyncMode` (`Relative Symlink` vs `Copy Files`).
struct IntraProjectSyncSheet: View {
    @Bindable var store: AppStore
    let context: IntraProjectSyncContext
    @Environment(\.dismiss) private var dismiss

    @State private var sourceAgentId: String
    @State private var destinationAgentIds: Set<String>
    @State private var syncMode: ProjectSyncMode
    @State private var plan: DryRunPlan?
    @State private var planError: String?
    @State private var isPlanning: Bool = false

    init(store: AppStore, context: IntraProjectSyncContext) {
        self.store = store
        self.context = context
        _sourceAgentId = State(initialValue: context.initialSourceAgentId)
        _destinationAgentIds = State(initialValue: context.initialDestinationAgentIds)
        _syncMode = State(initialValue: context.initialSyncMode)
    }

    private var mountedSourceTargets: [ProjectAgentTarget] {
        let mountedIds = Set(context.skill.agentInstances.filter { $0.mountState.isMounted && !$0.mountState.isBroken }.map(\.agentId))
        return context.workspace.agentTargets.filter { mountedIds.contains($0.id) }
    }

    private var eligibleDestinations: [ProjectAgentTarget] {
        context.workspace.agentTargets.filter { target in
            guard target.isEnabled && target.id != sourceAgentId else { return false }
            return syncMode == .copy || target.supportsSymlinkMount
        }
    }

    private var planTaskKey: String {
        "\(sourceAgentId)|\(syncMode.rawValue)|\(destinationAgentIds.sorted().joined(separator: ","))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Sync '\(context.skill.name.rawValue)' Across Project Agents")
                    .font(.headline)
                Text("Synchronize canonical files across agent directories inside '\(context.workspace.name)' without moving files out of the repo.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            // Canonical Source Picker
            VStack(alignment: .leading, spacing: 6) {
                Text("CANONICAL SOURCE AGENT")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                Picker("Source Agent", selection: $sourceAgentId) {
                    ForEach(mountedSourceTargets) { target in
                        Text("\(target.displayName) — \(target.relativeSkillsPath)/\(context.skill.name.rawValue)")
                            .tag(target.id)
                    }
                }
                .labelsHidden()
                .onChange(of: sourceAgentId) { _, newSource in
                    destinationAgentIds.remove(newSource)
                }
            }

            // Sync Mode Picker (Configurable)
            VStack(alignment: .leading, spacing: 6) {
                Text("SYNC MODE")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                Picker("Sync Mode", selection: $syncMode) {
                    ForEach(ProjectSyncMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: syncMode) { _, _ in
                    let allowed = Set(eligibleDestinations.map(\.id))
                    destinationAgentIds = destinationAgentIds.intersection(allowed)
                }

                Text(syncMode == .relativeSymlink
                     ? "Creates portable relative symlinks (e.g. ../../.agents/skills/\(context.skill.name.rawValue)) — works across teammates and CI in Git."
                     : "Copies standalone dereferenced files into each destination agent directory.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            // Destinations
            VStack(alignment: .leading, spacing: 6) {
                Text("DESTINATION AGENTS")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 6) {
                    ForEach(eligibleDestinations) { target in
                        Toggle(isOn: Binding<Bool>(
                            get: { destinationAgentIds.contains(target.id) },
                            set: { checked in
                                if checked { destinationAgentIds.insert(target.id) }
                                else { destinationAgentIds.remove(target.id) }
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

            // Dry-Run Preview
            VStack(alignment: .leading, spacing: 6) {
                Text("DRY-RUN FILESYSTEM PLAN")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                if destinationAgentIds.isEmpty {
                    Text("Select at least one destination agent.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(10)
                } else if isPlanning {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking symlink cycles & building Dry-Run plan…")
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
                            customDetail: "Contains \(plan.sensitiveFiles.joined(separator: ", ")). Syncing file copies across project directories duplicates these sensitive files inside the repository."
                        )
                    }
                    DryRunStepsListView(steps: plan.steps)
                }
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)

                Button {
                    guard let plan else { return }
                    Task {
                        let ok = await store.executeIntraProjectSync(plan, workspace: context.workspace)
                        if ok { dismiss() }
                    }
                } label: {
                    if store.isExecutingMutation {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Confirm & Sync (\(destinationAgentIds.count))")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(destinationAgentIds.isEmpty || plan == nil || planError != nil || isPlanning || store.isExecutingMutation)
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
        guard !destinationAgentIds.isEmpty else {
            plan = nil
            planError = nil
            return
        }
        isPlanning = true
        let pathsCopy = store.paths
        let skillName = context.skill.name
        let srcId = sourceAgentId
        let destIds = Array(destinationAgentIds).sorted()
        let mode = syncMode
        let ws = context.workspace

        let result: Result<DryRunPlan, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let op = IntraProjectSyncOperation(paths: pathsCopy)
                let built = try op.plan(
                    skillName: skillName,
                    sourceAgentId: srcId,
                    destinationAgentIds: destIds,
                    mode: mode,
                    workspace: ws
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
