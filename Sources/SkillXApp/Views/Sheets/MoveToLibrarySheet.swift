import SwiftUI
import SkillXCore

/// Dry-Run preview sheet for `MoveToLibraryOperation` (Red-Team F1/F3/F7, Review #14).
struct MoveToLibrarySheet: View {
    @Bindable var store: AppStore
    let context: MoveSheetContext
    @Environment(\.dismiss) private var dismiss

    private struct SourceOption: Identifiable, Hashable {
        let id: String // canonical path
        let url: URL
        let label: String
    }

    @State private var selectedCanonicalSource: URL
    @State private var selectedAgentIds: Set<String>
    @State private var plan: DryRunPlan?
    @State private var planError: String?
    @State private var isPlanning: Bool = false

    init(store: AppStore, context: MoveSheetContext) {
        self.store = store
        self.context = context
        _selectedCanonicalSource = State(initialValue: RootPathValidator.canonicalize(context.initialCanonicalSource))
        _selectedAgentIds = State(initialValue: context.initialSelectedAgentIds)
    }

    private var symlinkCapableTargets: [AgentTarget] {
        store.settings.targets.filter { $0.isEnabled && $0.supportsSymlinkMount }
    }

    /// Deduplicated canonical sources including `libraryPath` when present (Review #14).
    private var uniqueSourceOptions: [SourceOption] {
        var seen = Set<String>()
        var options: [SourceOption] = []

        if let lib = context.skill.libraryPath {
            let canon = RootPathValidator.canonicalize(lib)
            if seen.insert(canon.path).inserted {
                options.append(SourceOption(
                    id: canon.path,
                    url: canon,
                    label: "SkillX Library — \(DesignTokens.shortenHomePath(canon.path))"
                ))
            }
        }
        for inst in context.skill.agentInstances where !inst.mountState.isBroken {
            let canon = RootPathValidator.canonicalize(inst.resolvedPath ?? inst.path)
            if seen.insert(canon.path).inserted {
                options.append(SourceOption(
                    id: canon.path,
                    url: canon,
                    label: "\(inst.agentDisplayName) — \(DesignTokens.shortenHomePath(canon.path))"
                ))
            }
        }
        let initialCanon = RootPathValidator.canonicalize(context.initialCanonicalSource)
        if seen.insert(initialCanon.path).inserted {
            options.append(SourceOption(
                id: initialCanon.path,
                url: initialCanon,
                label: DesignTokens.shortenHomePath(initialCanon.path)
            ))
        }
        return options
    }

    private var planTaskKey: String {
        "\(selectedCanonicalSource.path)|\(selectedAgentIds.sorted().joined(separator: ","))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Move '\(context.skill.name.rawValue)' to SkillX Library")
                    .font(.headline)
                Text("Stores 1 canonical copy in ~/.skillx/library/ and symlinks it to selected agents.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            // Step 1: Canonical Source Picker (shown whenever >1 distinct canonical source exists)
            if uniqueSourceOptions.count > 1 {
                VStack(alignment: .leading, spacing: 6) {
                    Text("CANONICAL SOURCE")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Picker("Canonical Source", selection: $selectedCanonicalSource) {
                        ForEach(uniqueSourceOptions) { option in
                            Text(option.label).tag(option.url)
                        }
                    }
                    .labelsHidden()
                }
            }

            // Step 2: Target Agent Mounts
            VStack(alignment: .leading, spacing: 6) {
                Text("TARGET AGENT SYMLINKS")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 6) {
                    ForEach(symlinkCapableTargets) { target in
                        Toggle(target.displayName, isOn: Binding<Bool>(
                            get: { selectedAgentIds.contains(target.id) },
                            set: { checked in
                                if checked {
                                    selectedAgentIds.insert(target.id)
                                } else {
                                    selectedAgentIds.remove(target.id)
                                }
                            }
                        ))
                        .font(.system(size: 12.5))
                    }
                }
                .padding(10)
                .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 8))
            }

            // Step 3: Dry-Run Plan Log
            VStack(alignment: .leading, spacing: 6) {
                Text("DRY-RUN FILESYSTEM PLAN")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                if isPlanning {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Verifying ownership locks & computing Dry-Run plan…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                } else if let planError {
                    Label(planError, systemImage: "xmark.octagon.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(DesignTokens.statusError)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DesignTokens.statusError.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                } else if let plan {
                    if plan.hasSecretWarning {
                        SecretWarningBanner(sensitiveFiles: plan.sensitiveFiles)
                    }
                    DryRunStepsListView(steps: plan.steps)
                }
            }

            // Footer
            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    guard let plan else { return }
                    Task {
                        let ok = await store.executeMoveToLibrary(plan)
                        if ok { dismiss() }
                    }
                } label: {
                    if store.isExecutingMutation {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Confirm & Move to Library")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(plan == nil || planError != nil || isPlanning || store.isExecutingMutation)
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
        isPlanning = true
        let pathsCopy = store.paths
        let skillName = context.skill.name
        let source = selectedCanonicalSource
        let targetIds = Array(selectedAgentIds).sorted()
        let allTargets = store.settings.targets

        let result: Result<DryRunPlan, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let op = MoveToLibraryOperation(paths: pathsCopy)
                let built = try op.plan(
                    skillName: skillName,
                    canonicalSource: source,
                    targetAgentIds: targetIds,
                    allTargets: allTargets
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
