import SwiftUI
import AppKit
import SkillXCore

// MARK: - Navigation & UI State Types

enum SidebarSection: Hashable, Sendable {
    case allSkills
    case skillXLibrary
    case unmanagedLocal
    case drifted
    case healthIssues
    case externalAgentKit
    case externalOther
    case agent(String)
    case contextBudget
}

enum ListFilterChip: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case drifted = "Drifted"
    case skillX = "SkillX"
    case locked = "Locked"

    var id: String { rawValue }
}

enum InspectorTab: String, CaseIterable, Identifiable, Sendable {
    case overview = "Overview & Mounts"
    case diff = "Diff & Sync"
    case files = "Files"
    case history = "History"

    var id: String { rawValue }
}

struct MoveSheetContext: Identifiable, Sendable {
    let id = UUID()
    let skill: SkillRecord
    let initialCanonicalSource: URL
    let initialSelectedAgentIds: Set<String>
}

struct ToastMessage: Identifiable, Equatable, Sendable {
    let id = UUID()
    let title: String
    let subtitle: String?
    let isError: Bool

    init(title: String, subtitle: String? = nil, isError: Bool = false) {
        self.title = title
        self.subtitle = subtitle
        self.isError = isError
    }
}

// MARK: - AppStore

/// Shared `@MainActor @Observable` state owned at the `SkillXApp` level so
/// `FSEventsWatcher` and `OperationCoordinator` survive main window close (Red-Team F10/F13).
@MainActor
@Observable
final class AppStore {
    // Core services
    let paths: SkillXPaths
    let store: SettingsAndProfileStore
    let scanner: DirectoryScanner
    let tokenEstimator: TokenEstimator
    let watcher: FSEventsWatcher
    let coordinator: OperationCoordinator

    // Discovered state
    var skills: [SkillRecord] = []
    var lockfileErrors: [LockfileError] = []
    var agentTokenBreakdowns: [AgentTokenBreakdown] = []
    var lastScannedAt: Date?
    var lastScanDurationMs: Double = 0
    var isScanning: Bool = false
    var isWatcherLive: Bool = false
    var isGitAvailable: Bool = true

    // Settings & Profiles
    var settings: SkillXSettings = SkillXSettings()
    var profilesFile: SkillXProfilesFile = SkillXProfilesFile.defaultSeed()

    // Navigation & selection
    var sidebarSelection: SidebarSection = .allSkills {
        didSet {
            guard sidebarSelection != oldValue else { return }
            recomputeFilteredSkills()
            ensureSelectionInFilteredList()
        }
    }
    var listFilterChip: ListFilterChip = .all {
        didSet {
            guard listFilterChip != oldValue else { return }
            recomputeFilteredSkills()
            ensureSelectionInFilteredList()
        }
    }
    var searchText: String = "" {
        didSet {
            guard searchText != oldValue else { return }
            recomputeFilteredSkills()
            ensureSelectionInFilteredList()
        }
    }
    var selectedSkillID: String?
    var selectedInspectorTab: InspectorTab = .overview
    var searchFieldFocusTrigger: Int = 0

    func ensureSelectionInFilteredList() {
        let items = filteredSkills
        if let currentID = selectedSkillID, items.contains(where: { $0.id == currentID }) {
            return
        }
        selectedSkillID = items.first?.id
    }

    var currentSectionTitle: String {
        switch sidebarSelection {
        case .allSkills: return "All Skills"
        case .skillXLibrary: return "SkillX Library"
        case .unmanagedLocal: return "Unmanaged Local"
        case .drifted: return "Drifted"
        case .healthIssues: return "Health Issues"
        case .externalAgentKit: return "AgentKit (ak)"
        case .externalOther: return "Skills CLI & Plugins"
        case .agent(let agentId):
            return settings.targets.first(where: { $0.id == agentId })?.displayName ?? agentId
        case .contextBudget: return "Context Budget"
        }
    }

    // Modal sheets & mutations
    var moveSheetContext: MoveSheetContext?
    var deleteSheetPlan: DryRunPlan?
    var detachSheetPlan: DryRunPlan?
    var conflictSheetPlan: DryRunPlan?
    var isProfileEditorPresented: Bool = false
    var editingProfile: SkillProfile?
    private var activeMutationCount: Int = 0
    var isExecutingMutation: Bool { activeMutationCount > 0 }
    var toast: ToastMessage?

    // History cache for currently selected skill
    var selectedSkillHistory: [SkillSnapshot] = []
    var isLoadingHistory: Bool = false

    // Monotonic scan cancellation state (Red-Team F10)
    private var scanGeneration: UInt64 = 0
    private var activeScanTask: Task<Void, Never>?
    private var watcherTask: Task<Void, Never>?
    private var toastDismissTask: Task<Void, Never>?
    private var hasStarted: Bool = false

    init(paths: SkillXPaths = SkillXPaths()) {
        self.paths = paths
        self.store = SettingsAndProfileStore(paths: paths)
        self.scanner = DirectoryScanner(paths: paths)
        self.tokenEstimator = TokenEstimator()
        self.watcher = FSEventsWatcher(debounceInterval: 0.30)
        self.coordinator = OperationCoordinator(paths: paths, watcher: watcher)
    }

    var isLockfileGuardTripped: Bool {
        !lockfileErrors.isEmpty
    }

    /// True whenever a Dry-Run sheet or mutation is active (disables MenuBarExtra profile switching — Red-Team F10).
    var isMutationModalOpen: Bool {
        isExecutingMutation ||
        moveSheetContext != nil ||
        deleteSheetPlan != nil ||
        detachSheetPlan != nil ||
        conflictSheetPlan != nil
    }

    var activeProfile: SkillProfile? {
        profilesFile.activeProfile
    }

    // MARK: - Cached Derived State (Recomputed only on scan/settings/filter change)

    private(set) var filteredSkills: [SkillRecord] = []
    private(set) var totalSkillCount: Int = 0
    private(set) var skillXCount: Int = 0
    private(set) var unmanagedCount: Int = 0
    private(set) var driftedCount: Int = 0
    private(set) var healthIssuesCount: Int = 0
    private(set) var agentKitCount: Int = 0
    private(set) var otherExternalCount: Int = 0
    private(set) var actionableIssueSkills: [SkillRecord] = []

    @ObservationIgnored private var skillsByID: [String: SkillRecord] = [:]
    @ObservationIgnored private var enabledTargetIDs: Set<String> = []
    @ObservationIgnored private var effectiveRootIDsByAgent: [String: Set<String>] = [:]
    @ObservationIgnored private var agentSkillCounts: [String: Int] = [:]
    @ObservationIgnored private var agentInheritedOnlyIDs: [String: Set<String>] = [:]
    @ObservationIgnored private var searchIndexByID: [String: String] = [:]

    var selectedSkill: SkillRecord? {
        guard let selectedSkillID else { return nil }
        return skillsByID[selectedSkillID]
    }

    private func recomputeDerivedCaches() {
        let enabledIds = Set(settings.targets.filter(\.isEnabled).map(\.id))
        enabledTargetIDs = enabledIds

        var effectiveMap: [String: Set<String>] = [:]
        var inheritedOnlyMap: [String: Set<String>] = [:]
        for target in settings.targets {
            var ids: Set<String> = [target.id]
            var validInherited: Set<String> = []
            for inherited in target.inheritedRootIds where enabledIds.contains(inherited) {
                ids.insert(inherited)
                validInherited.insert(inherited)
            }
            effectiveMap[target.id] = ids
            if !validInherited.isEmpty {
                inheritedOnlyMap[target.id] = validInherited
            }
        }
        effectiveRootIDsByAgent = effectiveMap

        var byID: [String: SkillRecord] = Dictionary(minimumCapacity: skills.count)
        var searchMap: [String: String] = Dictionary(minimumCapacity: skills.count)
        var sx = 0, unm = 0, drift = 0, health = 0, ak = 0, otherExt = 0
        var issues: [SkillRecord] = []
        var countsByAgent: [String: Int] = [:]
        var inheritedSkillIDsByAgent: [String: Set<String>] = [:]

        for skill in skills {
            byID[skill.id] = skill
            searchMap[skill.id] = "\(skill.name.rawValue)\n\(skill.displayName)\n\(skill.description)\n\(skill.ownership.displayLabel)".lowercased()

            if skill.ownership.isSkillXManaged { sx += 1 }
            if skill.ownership.isUnmanagedLocal { unm += 1 }
            if skill.isDrifted { drift += 1 }
            if skill.hasHealthIssues { health += 1 }
            if skill.ownership.isAgentKit {
                ak += 1
            } else if skill.isProtected {
                otherExt += 1
            }
            if skill.isDrifted || skill.hasHealthIssues {
                issues.append(skill)
            }

            let mountedIds = Set(skill.agentInstances.compactMap { $0.mountState.isMounted ? $0.agentId : nil })
            for target in settings.targets where target.isEnabled {
                let effIds = effectiveMap[target.id] ?? [target.id]
                if !mountedIds.isDisjoint(with: effIds) {
                    countsByAgent[target.id, default: 0] += 1
                }
                if let validInherited = inheritedOnlyMap[target.id],
                   !mountedIds.contains(target.id),
                   !mountedIds.isDisjoint(with: validInherited) {
                    inheritedSkillIDsByAgent[target.id, default: []].insert(skill.id)
                }
            }
        }

        skillsByID = byID
        searchIndexByID = searchMap
        totalSkillCount = skills.count
        skillXCount = sx
        unmanagedCount = unm
        driftedCount = drift
        healthIssuesCount = health
        agentKitCount = ak
        otherExternalCount = otherExt
        actionableIssueSkills = issues
        agentSkillCounts = countsByAgent
        agentInheritedOnlyIDs = inheritedSkillIDsByAgent
    }

    private func recomputeFilteredSkills() {
        var result = skills

        switch sidebarSelection {
        case .allSkills, .contextBudget:
            break
        case .skillXLibrary:
            result = result.filter { $0.ownership.isSkillXManaged }
        case .unmanagedLocal:
            result = result.filter { $0.ownership.isUnmanagedLocal }
        case .drifted:
            result = result.filter { $0.isDrifted }
        case .healthIssues:
            result = result.filter { $0.hasHealthIssues }
        case .externalAgentKit:
            result = result.filter { $0.ownership.isAgentKit }
        case .externalOther:
            result = result.filter { $0.isProtected && !$0.ownership.isAgentKit }
        case .agent(let agentId):
            let effectiveIds = effectiveRootIds(forAgentId: agentId)
            result = result.filter { skill in
                skill.agentInstances.contains { effectiveIds.contains($0.agentId) && $0.mountState.isMounted }
            }
        }

        switch listFilterChip {
        case .all:
            break
        case .drifted:
            result = result.filter(\.isDrifted)
        case .skillX:
            result = result.filter { $0.ownership.isSkillXManaged }
        case .locked:
            result = result.filter(\.isProtected)
        }

        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            result = result.filter { skill in
                if let indexed = searchIndexByID[skill.id] {
                    return indexed.contains(q)
                }
                return skill.name.rawValue.lowercased().contains(q)
            }
        }

        filteredSkills = result
    }

    func effectiveRootIds(forAgentId agentId: String) -> Set<String> {
        if let cached = effectiveRootIDsByAgent[agentId] {
            return cached
        }
        var ids: Set<String> = [agentId]
        if let target = settings.targets.first(where: { $0.id == agentId }) {
            for inherited in target.inheritedRootIds where enabledTargetIDs.contains(inherited) {
                ids.insert(inherited)
            }
        }
        return ids
    }

    func skillCount(forAgentId agentId: String) -> Int {
        agentSkillCounts[agentId] ?? 0
    }

    func inheritedSkillCount(forAgentId agentId: String) -> Int {
        agentInheritedOnlyIDs[agentId]?.count ?? 0
    }

    /// Returns the inherited `SkillInstance` if `skill` is active in `target` via one of `target.inheritedRootIds`.
    func inheritedInstance(of skill: SkillRecord, for target: AgentTarget) -> SkillInstance? {
        guard !target.inheritedRootIds.isEmpty else { return nil }
        return skill.agentInstances.first {
            target.inheritedRootIds.contains($0.agentId)
                && enabledTargetIDs.contains($0.agentId)
                && $0.mountState.isMounted
                && !$0.mountState.isBroken
        }
    }

    func isSkillInheritedOnly(_ skill: SkillRecord, forAgentId agentId: String) -> Bool {
        agentInheritedOnlyIDs[agentId]?.contains(skill.id) ?? false
    }

    // MARK: - Startup & Watcher Lifecycle

    func startIfNeeded() {
        guard !hasStarted else { return }
        hasStarted = true

        // Load settings & profiles from ~/.skillx/ (only creates ~/.skillx/ if missing)
        if let loadedSettings = try? store.loadSettings() {
            settings = loadedSettings
        }
        recomputeDerivedCaches()
        if let loadedProfiles = try? store.loadProfiles() {
            profilesFile = loadedProfiles
        }

        Task {
            self.isGitAvailable = await coordinator.gitService.isGitAvailable()
        }

        rescan()
        startWatcher()
    }

    func rescan() {
        scanGeneration &+= 1
        let generation = scanGeneration
        activeScanTask?.cancel()
        isScanning = true

        if !isGitAvailable {
            Task {
                self.isGitAvailable = await coordinator.gitService.isGitAvailable(forceRefresh: true)
            }
        }

        let targetsSnapshot = settings.targets
        let scannerRef = scanner
        let estimatorRef = tokenEstimator

        activeScanTask = Task.detached(priority: .userInitiated) {
            let scanResult = scannerRef.scan(targets: targetsSnapshot)
            let budgets = estimatorRef.estimatePerAgent(skills: scanResult.skills, targets: targetsSnapshot)

            await MainActor.run { [weak self] in
                guard let self, self.scanGeneration == generation else { return }
                self.skills = scanResult.skills
                self.lockfileErrors = scanResult.lockfileErrors
                self.agentTokenBreakdowns = budgets
                self.lastScannedAt = scanResult.scannedAt
                self.lastScanDurationMs = scanResult.durationMs
                self.recomputeDerivedCaches()
                self.recomputeFilteredSkills()
                self.isScanning = false

                // Keep selection valid or pick first filtered skill
                if let currentID = self.selectedSkillID,
                   self.skillsByID[currentID] == nil {
                    self.selectedSkillID = self.filteredSkills.first?.id
                } else if self.selectedSkillID == nil {
                    self.selectedSkillID = self.filteredSkills.first?.id
                }
            }
        }
    }

    private func watchedURLs() -> [URL] {
        var urls: [URL] = [
            paths.libraryDirectory,
            paths.agentKitStateDirectory,
            paths.agentsDirectory
        ]
        for target in settings.targets where target.isEnabled {
            if let validated = try? paths.rootValidator.validate(rawPath: target.skillsPath) {
                urls.append(validated)
            }
        }
        return urls
    }

    private func startWatcher() {
        watcherTask?.cancel()
        let stream = watcher.start(
            watching: watchedURLs(),
            agentsDirectory: paths.agentsDirectory
        )
        isWatcherLive = true

        watcherTask = Task { [weak self] in
            for await _ in stream {
                guard let self, !Task.isCancelled else { break }
                self.rescan()
            }
        }
    }

    func updateSettings(_ newSettings: SkillXSettings) {
        do {
            try store.saveSettings(newSettings)
            settings = newSettings
            recomputeDerivedCaches()
            recomputeFilteredSkills()
            watcher.updateWatchedPaths(watchedURLs(), agentsDirectory: paths.agentsDirectory)
            rescan()
            showToast(title: "Settings saved", subtitle: "Updated watched agent directories")
        } catch {
            showToast(title: "Failed to save settings", subtitle: error.localizedDescription, isError: true)
        }
    }

    // MARK: - Safe External Open / Reveal (Red-Team F12)

    func revealInFinder(url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Always launches an explicit text-editor bundle ID (never raw `NSWorkspace.open(url)` which could run scripts).
    func openInEditor(url: URL) {
        let preferredBundleID = settings.defaultEditorBundleID
        let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: preferredBundleID)
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: EditorAppOption.fallbackBundleID)

        guard let appURL else {
            showToast(title: "Editor not found", subtitle: "Configure a default editor in Settings (⌘,).", isError: true)
            return
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config) { [weak self] _, error in
            if let error {
                Task { @MainActor in
                    self?.showToast(title: "Could not open in editor", subtitle: error.localizedDescription, isError: true)
                }
            }
        }
    }

    // MARK: - Guarded Mutations

    func requestMoveToLibrary(skill: SkillRecord, canonicalSource: URL? = nil) {
        guard !skill.isProtected else {
            showToast(title: "Skill is read-only", subtitle: skill.ownership.displayLabel, isError: true)
            return
        }
        guard !isLockfileGuardTripped else {
            showToast(title: "Mutations blocked", subtitle: "External lockfile is unreadable (fail-closed).", isError: true)
            return
        }
        guard let source = canonicalSource ?? skill.primarySourceURL else {
            showToast(title: "No readable source directory found", isError: true)
            return
        }
        let existingAgentIds = Set(
            skill.agentInstances
                .filter { $0.mountState.isMounted }
                .map(\.agentId)
        )
        let enabledSymlinkIds = Set(settings.targets.filter { $0.isEnabled && $0.supportsSymlinkMount }.map(\.id))
        let initialSelected = existingAgentIds.intersection(enabledSymlinkIds)
        moveSheetContext = MoveSheetContext(
            skill: skill,
            initialCanonicalSource: source,
            initialSelectedAgentIds: initialSelected.isEmpty ? Set(enabledSymlinkIds.prefix(1)) : initialSelected
        )
    }

    func executeMoveToLibrary(_ plan: DryRunPlan) async -> Bool {
        activeMutationCount += 1
        defer { activeMutationCount -= 1 }

        let targets = settings.targets
        do {
            try await coordinator.performMutation { paths, gitService in
                let op = MoveToLibraryOperation(paths: paths)
                try await op.execute(plan, allTargets: targets, gitService: gitService)
                let switcher = ProfileSwitcher(paths: paths)
                for agentId in plan.targetAgentIds {
                    _ = try? switcher.recordMountChange(
                        skillName: plan.skillName.rawValue,
                        agentId: agentId,
                        isMounted: true
                    )
                }
            }
            if let reloaded = try? store.loadProfiles() {
                profilesFile = reloaded
            }
            moveSheetContext = nil
            rescan()
            await loadHistory(for: plan.skillName)
            showToast(
                title: "Moved '\(plan.skillName.rawValue)' to SkillX Library",
                subtitle: "Mounted symlinks across \(plan.targetAgentIds.count) agent(s)"
            )
            return true
        } catch {
            showToast(title: "Move to Library failed", subtitle: error.localizedDescription, isError: true)
            return false
        }
    }

    func requestSafeDelete(skill: SkillRecord) {
        guard !skill.isProtected else {
            showToast(title: "Skill is read-only", subtitle: skill.ownership.displayLabel, isError: true)
            return
        }
        guard !isLockfileGuardTripped else {
            showToast(title: "Mutations blocked", subtitle: "External lockfile is unreadable (fail-closed).", isError: true)
            return
        }
        let pathsCopy = paths
        let targetsCopy = settings.targets
        let skillName = skill.name
        Task.detached(priority: .userInitiated) {
            do {
                let op = SafeDeleteOperation(paths: pathsCopy)
                let plan = try op.plan(skillName: skillName, allTargets: targetsCopy)
                await MainActor.run { [weak self] in
                    self?.deleteSheetPlan = plan
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.showToast(title: "Cannot delete '\(skillName.rawValue)'", subtitle: error.localizedDescription, isError: true)
                }
            }
        }
    }

    func executeSafeDelete(_ plan: DryRunPlan) async -> Bool {
        activeMutationCount += 1
        defer { activeMutationCount -= 1 }

        let targets = settings.targets
        do {
            try await coordinator.performMutation { paths, gitService in
                let op = SafeDeleteOperation(paths: paths)
                try await op.execute(plan, allTargets: targets, gitService: gitService)
                let switcher = ProfileSwitcher(paths: paths)
                _ = try? switcher.removeSkillFromAllProfiles(skillName: plan.skillName.rawValue)
            }
            if let reloaded = try? store.loadProfiles() {
                profilesFile = reloaded
            }
            deleteSheetPlan = nil
            rescan()
            showToast(
                title: "Moved '\(plan.skillName.rawValue)' to Trash",
                subtitle: "All agent symlinks cleaned up cleanly"
            )
            return true
        } catch {
            showToast(title: "Safe Delete failed", subtitle: error.localizedDescription, isError: true)
            return false
        }
    }

    func requestDetach(skill: SkillRecord) {
        guard skill.ownership.isSkillXManaged, !skill.isProtected else { return }
        let pathsCopy = paths
        let targetsCopy = settings.targets
        let skillName = skill.name
        Task.detached(priority: .userInitiated) {
            do {
                let mounter = SymlinkMounter(paths: pathsCopy)
                let plan = try mounter.planDetach(skillName: skillName, allTargets: targetsCopy)
                await MainActor.run { [weak self] in
                    if plan.preconditions.isEmpty {
                        self?.showToast(title: "No mounted symlinks to detach", subtitle: "Skill only exists in ~/.skillx/library/.")
                    } else {
                        self?.detachSheetPlan = plan
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.showToast(title: "Cannot detach '\(skillName.rawValue)'", subtitle: error.localizedDescription, isError: true)
                }
            }
        }
    }

    func executeDetach(_ plan: DryRunPlan) async -> Bool {
        activeMutationCount += 1
        defer { activeMutationCount -= 1 }

        let targets = settings.targets
        do {
            try await coordinator.performMutation { paths, _ in
                let mounter = SymlinkMounter(paths: paths)
                try mounter.executeDetach(plan, allTargets: targets)
                let switcher = ProfileSwitcher(paths: paths)
                for agentId in plan.targetAgentIds {
                    _ = try? switcher.recordMountChange(
                        skillName: plan.skillName.rawValue,
                        agentId: agentId,
                        isMounted: false
                    )
                }
            }
            if let reloaded = try? store.loadProfiles() {
                profilesFile = reloaded
            }
            detachSheetPlan = nil
            rescan()
            showToast(title: "Detached '\(plan.skillName.rawValue)'", subtitle: "Converted symlinks into standalone local copies")
            return true
        } catch {
            showToast(title: "Detach failed", subtitle: error.localizedDescription, isError: true)
            return false
        }
    }

    /// Single-agent toggle on a `skillx-managed` skill (immediate via OperationCoordinator, or routes loose copy to conflict Dry-Run).
    func toggleMount(skill: SkillRecord, target: AgentTarget, mount: Bool) {
        guard !skill.isProtected else { return }
        guard skill.ownership.isSkillXManaged else {
            requestMoveToLibrary(skill: skill)
            return
        }
        guard !isLockfileGuardTripped else {
            showToast(title: "Mutations blocked", subtitle: "External lockfile is unreadable.", isError: true)
            return
        }

        let targets = settings.targets
        let skillName = skill.name

        Task {
            activeMutationCount += 1
            defer { activeMutationCount -= 1 }

            do {
                let outcome: MountOutcome = try await coordinator.performMutation { paths, _ in
                    let mounter = SymlinkMounter(paths: paths)
                    let res = mount
                        ? try mounter.mount(skillName: skillName, target: target, allTargets: targets)
                        : try mounter.unmount(skillName: skillName, target: target, allTargets: targets)
                    if case .mounted = res {
                        let switcher = ProfileSwitcher(paths: paths)
                        _ = try? switcher.recordMountChange(skillName: skillName.rawValue, agentId: target.id, isMounted: true)
                    } else if case .unmounted = res {
                        let switcher = ProfileSwitcher(paths: paths)
                        _ = try? switcher.recordMountChange(skillName: skillName.rawValue, agentId: target.id, isMounted: false)
                    }
                    return res
                }

                switch outcome {
                case .mounted:
                    if let reloaded = try? store.loadProfiles() { profilesFile = reloaded }
                    rescan()
                    showToast(title: "Mounted '\(skillName.rawValue)'", subtitle: "Linked into \(target.displayName)")
                case .unmounted:
                    if let reloaded = try? store.loadProfiles() { profilesFile = reloaded }
                    rescan()
                    showToast(title: "Unmounted '\(skillName.rawValue)'", subtitle: "Removed symlink from \(target.displayName)")
                case .alreadyInDesiredState:
                    rescan()
                case .conflictWithLocalCopy:
                    if mount {
                        let mounter = SymlinkMounter(paths: paths)
                        conflictSheetPlan = try mounter.planReplaceConflict(
                            skillName: skillName,
                            target: target,
                            allTargets: targets
                        )
                    } else {
                        showToast(
                            title: "Existing local copy or external symlink in \(target.displayName)",
                            subtitle: "Use Delete… or Move to Library… instead of unmounting a non-SkillX path.",
                            isError: true
                        )
                    }
                }
            } catch {
                showToast(title: "Mount toggle failed", subtitle: error.localizedDescription, isError: true)
            }
        }
    }

    func executeReplaceConflict(_ plan: DryRunPlan) async -> Bool {
        activeMutationCount += 1
        defer { activeMutationCount -= 1 }
        let targets = settings.targets
        do {
            try await coordinator.performMutation { paths, _ in
                let mounter = SymlinkMounter(paths: paths)
                try mounter.executeReplaceConflict(plan, allTargets: targets)
                let switcher = ProfileSwitcher(paths: paths)
                for agentId in plan.targetAgentIds {
                    _ = try? switcher.recordMountChange(
                        skillName: plan.skillName.rawValue,
                        agentId: agentId,
                        isMounted: true
                    )
                }
            }
            if let reloaded = try? store.loadProfiles() {
                profilesFile = reloaded
            }
            conflictSheetPlan = nil
            rescan()
            showToast(title: "Replaced loose copy with symlink", subtitle: "Original copy backed up to ~/.skillx/backups/")
            return true
        } catch {
            showToast(title: "Conflict resolution failed", subtitle: error.localizedDescription, isError: true)
            return false
        }
    }

    // MARK: - Profile Operations

    func switchProfile(_ profile: SkillProfile) {
        guard !isMutationModalOpen else { return }
        guard !isLockfileGuardTripped else {
            showToast(title: "Profile switch blocked", subtitle: "External lockfile is unreadable.", isError: true)
            return
        }

        let currentSkills = skills
        let targets = settings.targets

        Task {
            activeMutationCount += 1
            defer { activeMutationCount -= 1 }

            do {
                let result: ProfileSwitchResult = try await coordinator.performMutation { paths, _ in
                    let switcher = ProfileSwitcher(paths: paths)
                    return try switcher.applyProfile(profile, skills: currentSkills, targets: targets)
                }
                if let reloaded = try? store.loadProfiles() {
                    profilesFile = reloaded
                }
                rescan()
                var subtitle = "+\(result.mountedCount) mounted, -\(result.unmountedCount) unmounted · ak skills untouched"
                if !result.skippedConflicts.isEmpty {
                    subtitle += " · \(result.skippedConflicts.count) conflict(s) skipped"
                }
                showToast(title: "Switched to '\(result.profileName)'", subtitle: subtitle)
            } catch {
                showToast(title: "Profile switch failed", subtitle: error.localizedDescription, isError: true)
            }
        }
    }

    func saveNewProfile(name: String, captureCurrentMounts: Bool) {
        do {
            let switcher = ProfileSwitcher(paths: paths)
            if captureCurrentMounts {
                profilesFile = try switcher.saveCurrentMountsAsProfile(name: name, skills: skills, activate: true)
            } else {
                profilesFile = try switcher.createProfile(name: name, mountsByAgent: [:], activate: false)
            }
            showToast(title: "Created profile '\(name)'")
        } catch {
            showToast(title: "Could not create profile", subtitle: error.localizedDescription, isError: true)
        }
    }

    func renameProfile(_ profile: SkillProfile, newName: String) {
        do {
            let switcher = ProfileSwitcher(paths: paths)
            profilesFile = try switcher.renameProfile(id: profile.id, newName: newName)
            showToast(title: "Renamed profile to '\(newName)'")
        } catch {
            showToast(title: "Could not rename profile", subtitle: error.localizedDescription, isError: true)
        }
    }

    func deleteProfile(_ profile: SkillProfile) {
        do {
            let switcher = ProfileSwitcher(paths: paths)
            profilesFile = try switcher.deleteProfile(id: profile.id)
            showToast(title: "Deleted profile '\(profile.name)'")
        } catch {
            showToast(title: "Could not delete profile", subtitle: error.localizedDescription, isError: true)
        }
    }

    // MARK: - Git Version History

    func loadHistory(for skillName: SkillName) async {
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        do {
            let snapshots = try await coordinator.gitService.listHistory(skillName: skillName)
            guard !Task.isCancelled else { return }
            isGitAvailable = true
            selectedSkillHistory = snapshots
        } catch GitHistoryError.gitUnavailable {
            guard !Task.isCancelled else { return }
            isGitAvailable = false
            selectedSkillHistory = []
        } catch {
            guard !Task.isCancelled else { return }
            selectedSkillHistory = []
        }
    }

    @discardableResult
    func saveSnapshot(skillName: SkillName, version: String?, message: String) async -> Bool {
        activeMutationCount += 1
        defer { activeMutationCount -= 1 }
        let targets = settings.targets
        do {
            let snap: SkillSnapshot? = try await coordinator.performMutation { paths, gitService in
                // Fail-closed live PreflightGuard before any Git/SKILL.md write (Review #4)
                let checker = PreflightGuard(paths: paths)
                try checker.verifyMutable(skillName: skillName, allTargets: targets)
                return try await gitService.saveSnapshot(skillName: skillName, version: version, message: message)
            }
            await loadHistory(for: skillName)
            rescan()
            if let snap {
                showToast(title: "Saved snapshot \(snap.shortHash)", subtitle: snap.version.map { "Version \($0)" })
            } else {
                showToast(title: "No changes to snapshot", subtitle: "Working tree matches latest commit")
            }
            return true
        } catch {
            showToast(title: "Snapshot failed", subtitle: error.localizedDescription, isError: true)
            return false
        }
    }

    func restoreSnapshot(skillName: SkillName, commit: String) async {
        activeMutationCount += 1
        defer { activeMutationCount -= 1 }
        let targets = settings.targets
        do {
            let restored: SkillSnapshot = try await coordinator.performMutation { paths, gitService in
                // Fail-closed live PreflightGuard before wiping/restoring library dir (Review #4)
                let checker = PreflightGuard(paths: paths)
                try checker.verifyMutable(skillName: skillName, allTargets: targets)
                return try await gitService.restoreSnapshot(skillName: skillName, commit: commit)
            }
            await loadHistory(for: skillName)
            rescan()
            showToast(title: "Restored '\(skillName.rawValue)'", subtitle: restored.message)
        } catch {
            showToast(title: "Restore failed", subtitle: error.localizedDescription, isError: true)
        }
    }

    // MARK: - Navigation Helpers

    func jumpToSkill(_ skill: SkillRecord, tab: InspectorTab = .overview) {
        sidebarSelection = .allSkills
        listFilterChip = .all
        searchText = ""
        selectedSkillID = skill.id
        selectedInspectorTab = tab
    }

    func showToast(title: String, subtitle: String? = nil, isError: Bool = false) {
        toastDismissTask?.cancel()
        toast = ToastMessage(title: title, subtitle: subtitle, isError: isError)
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}
