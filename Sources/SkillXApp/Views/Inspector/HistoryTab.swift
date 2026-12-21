import SwiftUI
import SkillXCore

/// Tab 4: Local Git Version History & 1-Click Rollback for `~/.skillx/library/` (Red-Team F4/F7).
struct HistoryTab: View {
    @Bindable var store: AppStore
    let skill: SkillRecord

    @State private var versionInput: String = ""
    @State private var noteInput: String = ""
    @State private var activeDiffSnapshot: SkillSnapshot?
    @State private var loadedDiff: SnapshotDiff?
    @State private var diffLoadError: String?
    @State private var loadingDiffSnapshotID: String?

    var body: some View {
        Group {
            if skill.isProtected {
                protectedReadOnlyView
            } else if !skill.ownership.isSkillXManaged {
                unmanagedEmptyState
            } else if !store.isGitAvailable {
                cltMissingNotice
            } else {
                managedHistoryView
            }
        }
        .task(id: skill.id) {
            versionInput = DesignTokens.bumpPatchVersion(skill.version)
            noteInput = ""
            if skill.ownership.isSkillXManaged {
                await store.loadHistory(for: skill.name)
            }
        }
        .sheet(item: $activeDiffSnapshot) { snap in
            snapshotDiffSheet(snapshot: snap)
        }
    }

    // MARK: - SkillX-Managed Timeline

    private var managedHistoryView: some View {
        VStack(spacing: 0) {
            // Save Snapshot bar
            VStack(alignment: .leading, spacing: 10) {
                Text("SAVE NEW SNAPSHOT")
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(.tertiary)

                HStack(spacing: 8) {
                    TextField("Version (e.g. 1.0.1)", text: $versionInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 120)

                    TextField("Snapshot note (e.g. tightened trigger description)", text: $noteInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))

                    Button {
                        let ver = versionInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        let msg = noteInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task {
                            let ok = await store.saveSnapshot(
                                skillName: skill.name,
                                version: ver.isEmpty ? nil : ver,
                                message: msg.isEmpty ? "Snapshot \(ver)" : msg
                            )
                            if ok {
                                noteInput = ""
                                versionInput = DesignTokens.bumpPatchVersion(ver.isEmpty ? skill.version : ver)
                            }
                        }
                    } label: {
                        Label("Save Snapshot", systemImage: "camera.aperture")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isExecutingMutation || store.isLockfileGuardTripped)
                }

                Text("Stored locally in ~/.skillx/library/.git. Live .env & secret keys are excluded via .gitignore.")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .background(DesignTokens.surfaceElevated)

            Divider().overlay(DesignTokens.borderSubtle)

            if store.isLoadingHistory {
                ProgressView("Loading Git history…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.selectedSkillHistory.isEmpty {
                ContentUnavailableView(
                    "No Snapshots Yet",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Save your first snapshot above to enable diffing and 1-click rollback.")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(store.selectedSkillHistory.enumerated()), id: \.element.id) { idx, snap in
                            if idx > 0 { Divider().overlay(DesignTokens.borderSubtle) }
                            snapshotRow(snap)
                        }
                    }
                }
            }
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

    private func snapshotRow(_ snap: SkillSnapshot) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if let version = snap.version {
                        Text("v\(version)")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(snap.shortHash)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if snap.isCurrent {
                        Text("Current")
                            .font(.system(size: 10.5, weight: .semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(DesignTokens.statusSynced.opacity(0.16), in: Capsule())
                            .foregroundStyle(DesignTokens.statusSynced)
                    }
                }

                Text(snap.message)
                    .font(.system(size: 12.5, weight: .medium))

                Text(snap.date, style: .relative)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }

            Spacer()

            if !snap.isCurrent {
                Button {
                    guard loadingDiffSnapshotID == nil else { return }
                    loadingDiffSnapshotID = snap.id
                    Task {
                        defer { loadingDiffSnapshotID = nil }
                        do {
                            loadedDiff = try await store.coordinator.gitService.diffAgainstCurrent(
                                skillName: skill.name,
                                fromCommit: snap.id
                            )
                            diffLoadError = nil
                        } catch {
                            loadedDiff = nil
                            diffLoadError = error.localizedDescription
                        }
                        activeDiffSnapshot = snap
                    }
                } label: {
                    if loadingDiffSnapshotID == snap.id {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Diff")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(loadingDiffSnapshotID != nil)

                Button("Restore") {
                    Task {
                        await store.restoreSnapshot(skillName: skill.name, commit: snap.id)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(store.isExecutingMutation || store.isLockfileGuardTripped)
            }
        }
        .padding(12)
        .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(DesignTokens.borderSubtle, lineWidth: 1)
        )
    }

    private func snapshotDiffSheet(snapshot: SkillSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Diff: \(snapshot.shortHash) → Current")
                        .font(.headline)
                    if let files = loadedDiff?.changedFiles, !files.isEmpty {
                        Text("Changed files: \(files.joined(separator: ", "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Close") {
                    activeDiffSnapshot = nil
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(14)

            Divider()

            if let diffLoadError {
                ContentUnavailableView(
                    "Could Not Load Diff",
                    systemImage: "exclamationmark.triangle",
                    description: Text(diffLoadError)
                )
            } else if let rows = loadedDiff?.skillMDDiff, rows.contains(where: { $0.kind != .unchanged }) {
                SideBySideDiffTableView(rows: rows)
            } else {
                ContentUnavailableView(
                    "No SKILL.md Differences",
                    systemImage: "checkmark.circle",
                    description: Text("SKILL.md is identical between this snapshot and the current working copy.")
                )
            }
        }
        .frame(minWidth: 760, minHeight: 460)
    }

    // MARK: - Secondary States

    private var unmanagedEmptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text("Version History Requires SkillX Library")
                .font(.headline)
            Text("Move '\(skill.name.rawValue)' into ~/.skillx/library/ to enable automatic local Git snapshots, diffing, and 1-click rollback.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Button {
                store.requestMoveToLibrary(skill: skill)
            } label: {
                Label("Move to Library…", systemImage: "tray.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .disabled(store.isLockfileGuardTripped)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var protectedReadOnlyView: some View {
        VStack(spacing: 12) {
            Image(systemName: DesignTokens.ownershipSymbol(for: skill.ownership))
                .font(.system(size: 32))
                .foregroundStyle(DesignTokens.ownershipColor(for: skill.ownership))
            Text("Externally Versioned Skill")
                .font(.headline)
            Text("Managed by \(skill.ownership.displayLabel). Version upgrades and rollbacks are handled by the external manager, not SkillX.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)
            if let version = skill.version {
                Text("Current Version: v\(version)")
                    .font(.system(size: 12, design: .monospaced))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(DesignTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var cltMissingNotice: some View {
        VStack(spacing: 12) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 32))
                .foregroundStyle(DesignTokens.statusDrifted)
            Text("Git Command Line Tools Required")
                .font(.headline)
            Text("SkillX uses macOS /usr/bin/git for local library snapshots. Run `xcode-select --install` in Terminal, then click Rescan.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}
