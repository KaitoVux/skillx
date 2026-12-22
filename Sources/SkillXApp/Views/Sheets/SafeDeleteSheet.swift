import SwiftUI
import SkillXCore

/// Dry-Run preview sheet for `SafeDeleteOperation` (moves to macOS Trash + cleans symlinks) (Red-Team F1/F3).
struct SafeDeleteSheet: View {
    @Bindable var store: AppStore
    let plan: DryRunPlan

    var body: some View {
        DryRunConfirmationSheet(
            title: "Move '\(plan.skillName.rawValue)' to Trash",
            subtitle: "Moves skill directories to macOS Trash (recoverable via Put Back) and unlinks all agent symlinks.",
            confirmLabel: "Move to Trash",
            isDestructive: true,
            plan: plan,
            isExecuting: store.isExecutingMutation
        ) {
            Task { _ = await store.executeSafeDelete(plan) }
        }
    }
}

/// Reusable Dry-Run Confirmation Sheet used by Safe Delete, Detach, and Conflict Replacement.
struct DryRunConfirmationSheet: View {
    let title: String
    let subtitle: String
    let confirmLabel: String
    let isDestructive: Bool
    let plan: DryRunPlan
    let isExecuting: Bool
    let onConfirm: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            if plan.hasSecretWarning {
                SecretWarningBanner(sensitiveFiles: plan.sensitiveFiles)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("DRY-RUN FILESYSTEM PLAN")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                DryRunStepsListView(steps: plan.steps)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(role: isDestructive ? .destructive : nil) {
                    onConfirm()
                } label: {
                    if isExecuting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(confirmLabel)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(isDestructive ? DesignTokens.statusError : .accentColor)
                .disabled(isExecuting)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(20)
        .frame(width: 580)
    }
}

struct SecretWarningBanner: View {
    let sensitiveFiles: [String]
    var customDetail: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "key.fill")
                .foregroundStyle(DesignTokens.statusDrifted)
                .font(.system(size: 14))
            VStack(alignment: .leading, spacing: 3) {
                Text("Sensitive Credentials Detected")
                    .font(.system(size: 12, weight: .semibold))
                Text(customDetail ?? "Contains \(sensitiveFiles.joined(separator: ", ")). SkillX excludes .env* & keys from ~/.skillx/library/.git via .gitignore and enforces 0700 directory permissions.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.statusDrifted.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(DesignTokens.statusDrifted.opacity(0.35), lineWidth: 1)
        )
    }
}

struct DryRunStepsListView: View {
    let steps: [DryRunStep]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(steps) { step in
                    HStack(alignment: .top, spacing: 8) {
                        Text(step.kind.badgeTag)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .frame(width: 68)
                            .background(badgeColor(for: step.kind).opacity(0.18), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(badgeColor(for: step.kind))

                        Text(DesignTokens.shortenHomePath(step.summary))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 220)
        .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(DesignTokens.borderSubtle, lineWidth: 1)
        )
    }

    private func badgeColor(for kind: DryRunStepKind) -> Color {
        switch kind {
        case .guardVerified: return DesignTokens.ownerAgentKit
        case .copy, .symlink, .relativeSymlink, .detachCopy: return Color.accentColor
        case .backup, .secretWarning, .gitTrackedWarning: return DesignTokens.statusDrifted
        case .trash, .removeSymlink: return DesignTokens.statusError
        case .gitCommit, .gitExcludeUpdate: return DesignTokens.statusSynced
        }
    }
}
