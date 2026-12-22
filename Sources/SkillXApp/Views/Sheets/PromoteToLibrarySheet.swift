import SwiftUI
import SkillXCore

/// Dry-Run preview sheet for non-destructively promoting a project skill into `~/.skillx/library/`.
struct PromoteToLibrarySheet: View {
    @Bindable var store: AppStore
    let context: PromoteToLibraryContext
    @Environment(\.dismiss) private var dismiss

    @State private var plan: DryRunPlan?
    @State private var planError: String?
    @State private var isPlanning: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Promote '\(context.skillName.rawValue)' to Global Library")
                    .font(.headline)
                Text("Copies this skill from '\(context.workspace.name)' into ~/.skillx/library/ with a Git snapshot. Your project repository files stay 100% untouched.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            if let plan, plan.willOverwriteLibrary {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DesignTokens.statusDrifted)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("'\(context.skillName.rawValue)' already exists in ~/.skillx/library/")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Promoting will update the Global Library copy and commit a new snapshot. Previous revisions remain rollback-safe in History.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DesignTokens.statusDrifted.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(DesignTokens.statusDrifted.opacity(0.35), lineWidth: 1))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("DRY-RUN FILESYSTEM PLAN")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                if isPlanning {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Verifying global lockfiles & internal symlinks…")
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
                        SecretWarningBanner(sensitiveFiles: plan.sensitiveFiles)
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
                        let ok = await store.executePromoteToLibrary(plan, sourceProjectName: context.workspace.name)
                        if ok { dismiss() }
                    }
                } label: {
                    if store.isExecutingMutation {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(plan?.willOverwriteLibrary == true ? "Update Global Library" : "Confirm & Promote")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(plan == nil || planError != nil || isPlanning || store.isExecutingMutation)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(20)
        .frame(width: 590)
        .task {
            await computePlan()
        }
    }

    private func computePlan() async {
        isPlanning = true
        let pathsCopy = store.paths
        let skillName = context.skillName
        let sourceURL = context.sourceURL
        let ws = context.workspace
        let globalTargets = store.settings.targets

        let result: Result<DryRunPlan, Error> = await Task.detached(priority: .userInitiated) {
            do {
                let op = PromoteToLibraryOperation(paths: pathsCopy)
                let built = try op.plan(
                    skillName: skillName,
                    sourceURL: sourceURL,
                    workspace: ws,
                    allGlobalTargets: globalTargets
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
