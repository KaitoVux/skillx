import SwiftUI
import SkillXCore

struct MainWindowView: View {
    @Bindable var store: AppStore

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            NavigationSplitView {
                SidebarView(store: store)
            } content: {
                SkillListView(store: store)
            } detail: {
                if store.sidebarSelection == .contextBudget {
                    ContextBudgetView(store: store)
                } else if let skill = store.selectedSkill {
                    SkillInspectorView(store: store, skill: skill)
                } else {
                    ContentUnavailableView(
                        "Select a Skill",
                        systemImage: "square.stack.3d.up",
                        description: Text("Choose a skill from the list to inspect mounts, diffs, files, and Git version history.")
                    )
                }
            }
            .navigationSplitViewStyle(.balanced)
            .frame(minWidth: 980, minHeight: 640)
            .toolbar {
                ToolbarItemGroup(placement: .automatic) {
                    // Live FSEvents pill matching prototype `.live-pill`
                    HStack(spacing: 5) {
                        Circle()
                            .fill(store.isWatcherLive ? DesignTokens.statusSynced : DesignTokens.statusDrifted)
                            .frame(width: 6, height: 6)
                        Text(store.isWatcherLive ? "Live" : "Idle")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(store.isWatcherLive ? DesignTokens.statusSyncedText : DesignTokens.statusDriftedText)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (store.isWatcherLive ? DesignTokens.statusSynced : DesignTokens.statusDrifted).opacity(0.14),
                        in: Capsule()
                    )
                    .help("FSEvents live filesystem watcher")

                    // Profile Picker in Global scope, or active Project Policy pill in Project scope
                    if let ws = store.activeScope.projectWorkspace {
                        Button {
                            store.editingProject = ws
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(DesignTokens.projectScope)
                                    .frame(width: 6.5, height: 6.5)
                                Text(ws.name)
                                    .font(.system(size: 12, weight: .semibold))
                                Text("· \(ws.effectiveMountMode(defaults: store.settings).shortLabel) / \(ws.effectiveSyncMode(defaults: store.settings).shortLabel)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .help("Configure project mount & sync modes")
                    } else {
                        Menu {
                            ForEach(store.profilesFile.profiles) { profile in
                                Button {
                                    if profile.id != store.profilesFile.activeProfileId {
                                        store.switchProfile(profile)
                                    }
                                } label: {
                                    if profile.id == store.profilesFile.activeProfileId {
                                        Label(profile.name, systemImage: "checkmark")
                                    } else {
                                        Text(profile.name)
                                    }
                                }
                            }
                            Divider()
                            Button("New Profile…") {
                                store.editingProfile = nil
                                store.isProfileEditorPresented = true
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "person.2.crop.square.stack")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                Text("Profile: \(store.activeProfile?.name ?? "Default")")
                                    .font(.system(size: 12, weight: .medium))
                            }
                        }
                        .disabled(store.isMutationModalOpen)
                        .help("Switch active Global SkillX Profile")
                    }

                    Button {
                        store.rescan(forceRefreshGlobalSnapshot: true)
                    } label: {
                        Label("Rescan", systemImage: store.isScanning ? "arrow.trianglehead.2.clockwise.rotate.90" : "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                    .help("Force full rescan (⌘R)")
                    .accessibilityLabel("Rescan")

                    SettingsLink {
                        Image(systemName: "gearshape")
                    }
                    .help("Settings (⌘,)")
                    .accessibilityLabel("Settings")
                }
            }

            if let toast = store.toast {
                ToastOverlay(toast: toast) {
                    store.toast = nil
                }
                .padding(16)
            }
        }
        // Modal Sheets
        .sheet(item: $store.moveSheetContext) { ctx in
            MoveToLibrarySheet(store: store, context: ctx)
        }
        .sheet(item: $store.deleteSheetPlan) { plan in
            SafeDeleteSheet(store: store, plan: plan)
        }
        .sheet(item: $store.detachSheetPlan) { plan in
            DryRunConfirmationSheet(
                title: "Detach '\(plan.skillName.rawValue)' from Library",
                subtitle: "Replaces SkillX Library symlinks with standalone local copies.",
                confirmLabel: "Confirm & Detach",
                isDestructive: false,
                plan: plan,
                isExecuting: store.isExecutingMutation
            ) {
                Task { _ = await store.executeDetach(plan) }
            }
        }
        .sheet(item: $store.conflictSheetPlan) { plan in
            DryRunConfirmationSheet(
                title: "Replace Loose Copy with Symlink",
                subtitle: "Backs up the loose directory to ~/.skillx/backups/ before linking to ~/.skillx/library/.",
                confirmLabel: "Backup & Link",
                isDestructive: false,
                plan: plan,
                isExecuting: store.isExecutingMutation
            ) {
                Task { _ = await store.executeReplaceConflict(plan) }
            }
        }
        .sheet(isPresented: $store.isProfileEditorPresented) {
            ProfileEditorSheet(store: store)
        }
        .sheet(item: $store.mountToProjectContext) { ctx in
            MountToProjectSheet(store: store, context: ctx)
        }
        .sheet(item: $store.promoteSheetContext) { ctx in
            PromoteToLibrarySheet(store: store, context: ctx)
        }
        .sheet(item: $store.intraProjectSyncContext) { ctx in
            IntraProjectSyncSheet(store: store, context: ctx)
        }
        .sheet(item: $store.projectDeleteSheetContext) { ctx in
            DryRunConfirmationSheet(
                title: "Remove '\(ctx.plan.skillName.rawValue)' from \(ctx.workspace.name)",
                subtitle: "Deletes/unlinks strictly inside this project. ~/.skillx/library/ and Global mounts are never modified.",
                confirmLabel: "Remove from Project",
                isDestructive: true,
                plan: ctx.plan,
                isExecuting: store.isExecutingMutation
            ) {
                Task { _ = await store.executeProjectSafeDelete(ctx) }
            }
        }
        .sheet(item: $store.editingProject) { ws in
            ProjectSettingsSheet(store: store, workspace: ws)
        }
    }
}
