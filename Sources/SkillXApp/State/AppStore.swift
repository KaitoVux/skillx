import SwiftUI
import AppKit
import SkillXCore

// MARK: - Navigation & UI State Types

enum SidebarSection: Hashable, Sendable {
    case allSkills
    case projectOnly
    case skillXLibrary
    case unmanagedLocal
    case availableInLibrary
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

struct MountToProjectContext: Identifiable, Sendable {
    let id = UUID()
    let skillName: SkillName
    let workspace: ProjectWorkspace
    let initialMode: ProjectMountMode
    let initialAutoGitExclude: Bool
    let initialSelectedAgentIds: Set<String>
}

struct PromoteToLibraryContext: Identifiable, Sendable {
    let id = UUID()
    let skillName: SkillName
    let sourceURL: URL
    let workspace: ProjectWorkspace
}

struct IntraProjectSyncContext: Identifiable, Sendable {
    let id = UUID()
    let skill: SkillRecord
    let workspace: ProjectWorkspace
    let initialSourceAgentId: String
    let initialDestinationAgentIds: Set<String>
    let initialSyncMode: ProjectSyncMode
}

struct ProjectDeleteSheetContext: Identifiable, Sendable {
    let id = UUID()
    let plan: DryRunPlan
    let workspace: ProjectWorkspace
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
    var availableLibrarySkills: [SkillRecord] = []
    var lockfileErrors: [LockfileError] = []
    var globalLockfileErrors: [LockfileError] = []
    var globalSkillXCount: Int = 0
    var globalAgentKitCount: Int = 0
    var escapedAgentRootErrors: [String] = []
    var agentTokenBreakdowns: [AgentTokenBreakdown] = []
    var effectiveProjectTokenBreakdowns: [EffectiveAgentTokenBreakdown] = []
    var isCurrentProjectGitRepo: Bool = false
    var currentProjectGitBranch: String?
    var lastScannedAt: Date?
    var lastScanDurationMs: Double = 0
    var isScanning: Bool = false
    var isWatcherLive: Bool = false
    var isGitAvailable: Bool = true

    // Settings, Profiles & Projects (Scope Switcher)
    var settings: SkillXSettings = SkillXSettings()
    var profilesFile: SkillXProfilesFile = SkillXProfilesFile.defaultSeed()
    var projectsFile: SkillXProjectsFile = SkillXProjectsFile.empty()
    var activeScope: SkillScope = .global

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
        case .allSkills: return activeScope.isProject ? "All Active" : "All Skills"
        case .projectOnly: return "Project Only"
        case .skillXLibrary: return activeScope.isProject ? "From Library" : "SkillX Library"
        case .unmanagedLocal: return activeScope.isProject ? "Repo Local" : "Unmanaged Local"
        case .availableInLibrary: return "Available in Library"
        case .drifted: return "Drifted"
        case .healthIssues: return "Health Issues"
        case .externalAgentKit: return "AgentKit (ak)"
        case .externalOther: return activeScope.isProject ? "Skills CLI (lock)" : "Skills CLI & Plugins"
        case .agent(let agentId):
            return activeDisplayTargets.first(where: { $0.id == agentId })?.displayName ?? agentId
        case .contextBudget: return "Context Budget"
        }
    }

    /// True when `skill` is a Global skill shown read-only inside an active Project workspace.
    func isInheritedFromGlobal(_ skill: SkillRecord) -> Bool {
        activeScope.isProject && !skill.isProjectScope && !skill.isAvailableFromLibraryOnly
    }

    /// Targets for the active scope (global roots in Global scope; project-relative roots in Project scope).
    var activeDisplayTargets: [AgentTarget] {
        switch activeScope {
        case .global:
            return settings.targets
        case .project(let ws):
            let root = ws.resolvedRootURL(homeDirectory: paths.homeDirectory)
            return ws.agentTargets.map { $0.asAgentTarget(projectRoot: root) }
        }
    }

    // Modal sheets & mutations
    var moveSheetContext: MoveSheetContext?
    var deleteSheetPlan: DryRunPlan?
    var projectDeleteSheetContext: ProjectDeleteSheetContext?
    var detachSheetPlan: DryRunPlan?
    var conflictSheetPlan: DryRunPlan?
    var mountToProjectContext: MountToProjectContext?
    var promoteSheetContext: PromoteToLibraryContext?
    var intraProjectSyncContext: IntraProjectSyncContext?
    var editingProject: ProjectWorkspace?
    var isProfileEditorPresented: Bool = false
    var editingProfile: SkillProfile?
    private var activeMutationCount: Int = 0
    var isExecutingMutation: Bool { activeMutationCount > 0 }
    var toast: ToastMessage?

    // History cache for currently selected skill
    var selectedSkillHistory: [SkillSnapshot] = []
    var isLoadingHistory: Bool = false

    // Monotonic scan cancellation state (Red-Team F10 / F4)
    private var scanGeneration: UInt64 = 0
    private var activeScanTask: Task<Void, Never>?
    private var watcherTask: Task<Void, Never>?
    private var toastDismissTask: Task<Void, Never>?
    private var hasStarted: Bool = false
    private var pendingSelectionIDAfterScan: String?
    @ObservationIgnored private var cachedGlobalSkills: [SkillRecord] = []
    @ObservationIgnored private let scanQueue = DispatchQueue(label: "dev.skillx.scanner", qos: .userInitiated)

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

    var isGlobalLockfileGuardTripped: Bool {
        !globalLockfileErrors.isEmpty
    }

    /// True whenever a Dry-Run sheet or mutation is active (disables MenuBarExtra profile switching — Red-Team F10 / F4).
    var isMutationModalOpen: Bool {
        isExecutingMutation ||
        moveSheetContext != nil ||
        deleteSheetPlan != nil ||
        projectDeleteSheetContext != nil ||
        detachSheetPlan != nil ||
        conflictSheetPlan != nil ||
        mountToProjectContext != nil ||
        promoteSheetContext != nil ||
        intraProjectSyncContext != nil ||
        editingProject != nil
    }

    var activeProfile: SkillProfile? {
        profilesFile.activeProfile
    }

    // MARK: - Cached Derived State (Recomputed only on scan/settings/filter change)

    private(set) var filteredSkills: [SkillRecord] = []
    private(set) var inheritedGlobalSkills: [SkillRecord] = []
    private(set) var totalSkillCount: Int = 0
    private(set) var effectiveTotalSkillCount: Int = 0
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
    @ObservationIgnored private var agentProjectSkillCounts: [String: Int] = [:]
    @ObservationIgnored private var agentGlobalSkillCounts: [String: Int] = [:]
    @ObservationIgnored private var agentGlobalSkillIDs: [String: Set<String>] = [:]
    @ObservationIgnored private var agentInheritedOnlyIDs: [String: Set<String>] = [:]
    @ObservationIgnored private var searchIndexByID: [String: String] = [:]

    var selectedSkill: SkillRecord? {
        guard let selectedSkillID else { return nil }
        return skillsByID[selectedSkillID]
    }

    private func recomputeDerivedCaches() {
        let targetsForScope = activeDisplayTargets
        let enabledIds = Set(targetsForScope.filter(\.isEnabled).map(\.id))
        enabledTargetIDs = enabledIds

        var effectiveMap: [String: Set<String>] = [:]
        var inheritedOnlyMap: [String: Set<String>] = [:]
        for target in targetsForScope {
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

        var byID: [String: SkillRecord] = Dictionary(minimumCapacity: skills.count + availableLibrarySkills.count + cachedGlobalSkills.count)
        var searchMap: [String: String] = Dictionary(minimumCapacity: skills.count + availableLibrarySkills.count + cachedGlobalSkills.count)
        var sx = 0, unm = 0, drift = 0, health = 0, ak = 0, otherExt = 0
        var issues: [SkillRecord] = []
        var countsByAgent: [String: Int] = [:]
        var projCountsByAgent: [String: Int] = [:]
        var globCountsByAgent: [String: Int] = [:]
        var globSkillIDsByAgent: [String: Set<String>] = [:]
        var inheritedSkillIDsByAgent: [String: Set<String>] = [:]
        var projectNamesByAgent: [String: Set<SkillName>] = [:]
        var allProjectNames: Set<SkillName> = []

        for skill in skills {
            byID[skill.id] = skill
            searchMap[skill.id] = "\(skill.name.rawValue)\n\(skill.displayName)\n\(skill.description)\n\(skill.ownership.displayLabel)".lowercased()
            allProjectNames.insert(skill.name)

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

            let activeInstances = skill.agentInstances.filter {
                $0.mountState.isMounted && (activeScope.isProject ? !$0.mountState.isBroken : true)
            }
            let mountedIds = Set(activeInstances.map(\.agentId))
            for target in targetsForScope where target.isEnabled {
                let effIds = effectiveMap[target.id] ?? [target.id]
                if !mountedIds.isDisjoint(with: effIds) {
                    countsByAgent[target.id, default: 0] += 1
                    if activeScope.isProject {
                        projCountsByAgent[target.id, default: 0] += 1
                        projectNamesByAgent[target.id, default: []].insert(skill.name)
                    }
                }
                if let validInherited = inheritedOnlyMap[target.id],
                   !mountedIds.contains(target.id),
                   !mountedIds.isDisjoint(with: validInherited) {
                    inheritedSkillIDsByAgent[target.id, default: []].insert(skill.id)
                }
            }
        }

        // In Project scope, compute Inherited Global skills matching TokenEstimator.estimateEffectiveProjectTotal
        var activeInheritedGlobal: [SkillRecord] = []
        if let ws = activeScope.projectWorkspace {
            let enabledGlobalTargets = settings.targets.filter(\.isEnabled)
            let enabledGlobalById = Dictionary(uniqueKeysWithValues: enabledGlobalTargets.map { ($0.id, $0) })

            var globalEffectiveRootIDsByProjAgent: [String: Set<String>] = [:]
            var allMappedGlobalRootIDs: Set<String> = []
            for projTarget in ws.agentTargets where projTarget.isEnabled {
                var rootIDs: Set<String> = []
                for gid in TokenEstimator.globalTargetIds(forProjectAgentId: projTarget.id) {
                    guard let gt = enabledGlobalById[gid] else { continue }
                    rootIDs.insert(gt.id)
                    for inh in gt.inheritedRootIds where enabledGlobalById[inh] != nil {
                        rootIDs.insert(inh)
                    }
                }
                globalEffectiveRootIDsByProjAgent[projTarget.id] = rootIDs
                allMappedGlobalRootIDs.formUnion(rootIDs)
            }

            for gSkill in cachedGlobalSkills {
                let mountedGlobalRootIDs = Set(
                    gSkill.agentInstances.compactMap { ($0.mountState.isMounted && !$0.mountState.isBroken) ? $0.agentId : nil }
                )
                guard !mountedGlobalRootIDs.isDisjoint(with: allMappedGlobalRootIDs) else { continue }

                var usedByAnyView = false
                if !allProjectNames.contains(gSkill.name) {
                    activeInheritedGlobal.append(gSkill)
                    usedByAnyView = true
                }

                for projTarget in ws.agentTargets where projTarget.isEnabled {
                    if projectNamesByAgent[projTarget.id]?.contains(gSkill.name) == true {
                        continue // Shadowed by project skill for this agent
                    }
                    let mappedRoots = globalEffectiveRootIDsByProjAgent[projTarget.id] ?? []
                    if !mountedGlobalRootIDs.isDisjoint(with: mappedRoots) {
                        globCountsByAgent[projTarget.id, default: 0] += 1
                        countsByAgent[projTarget.id, default: 0] += 1
                        globSkillIDsByAgent[projTarget.id, default: []].insert(gSkill.id)
                        usedByAnyView = true
                    }
                }

                if usedByAnyView {
                    byID[gSkill.id] = gSkill
                    searchMap[gSkill.id] = "\(gSkill.name.rawValue)\n\(gSkill.displayName)\n\(gSkill.description)\n\(gSkill.ownership.displayLabel)\nglobal".lowercased()
                }
            }
        }

        // Index availableLibrarySkills in skillsByID so selecting them populates Inspector (Red-Team F4)
        for libSkill in availableLibrarySkills {
            byID[libSkill.id] = libSkill
            searchMap[libSkill.id] = "\(libSkill.name.rawValue)\n\(libSkill.displayName)\n\(libSkill.description)\nSkillX Library".lowercased()
        }

        skillsByID = byID
        searchIndexByID = searchMap
        inheritedGlobalSkills = activeInheritedGlobal
        totalSkillCount = skills.count
        effectiveTotalSkillCount = skills.count + activeInheritedGlobal.count
        skillXCount = sx
        unmanagedCount = unm
        driftedCount = drift
        healthIssuesCount = health
        agentKitCount = ak
        otherExternalCount = otherExt
        actionableIssueSkills = issues
        agentSkillCounts = countsByAgent
        agentProjectSkillCounts = projCountsByAgent
        agentGlobalSkillCounts = globCountsByAgent
        agentGlobalSkillIDs = globSkillIDsByAgent
        agentInheritedOnlyIDs = inheritedSkillIDsByAgent
    }

    private func recomputeFilteredSkills() {
        var result: [SkillRecord]

        switch sidebarSelection {
        case .availableInLibrary:
            result = availableLibrarySkills
        case .allSkills, .contextBudget:
            result = activeScope.isProject ? (skills + inheritedGlobalSkills) : skills
        case .projectOnly:
            result = skills
        case .skillXLibrary:
            result = skills.filter { $0.ownership.isSkillXManaged }
        case .unmanagedLocal:
            result = skills.filter { $0.ownership.isUnmanagedLocal }
        case .drifted:
            result = skills.filter { $0.isDrifted }
        case .healthIssues:
            result = skills.filter { $0.hasHealthIssues }
        case .externalAgentKit:
            result = skills.filter { $0.ownership.isAgentKit }
        case .externalOther:
            result = skills.filter { $0.isProtected && !$0.ownership.isAgentKit }
        case .agent(let agentId):
            let effectiveIds = effectiveRootIds(forAgentId: agentId)
            if activeScope.isProject {
                let projectMatched = skills.filter { skill in
                    skill.agentInstances.contains {
                        effectiveIds.contains($0.agentId) && $0.mountState.isMounted && !$0.mountState.isBroken
                    }
                }
                let globIDs = agentGlobalSkillIDs[agentId] ?? []
                let globalMatched = cachedGlobalSkills.filter { globIDs.contains($0.id) }
                result = projectMatched + globalMatched
            } else {
                result = skills.filter { skill in
                    skill.agentInstances.contains { effectiveIds.contains($0.agentId) && $0.mountState.isMounted }
                }
            }
        }

        if sidebarSelection != .availableInLibrary {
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
        if let target = activeDisplayTargets.first(where: { $0.id == agentId }) {
            for inherited in target.inheritedRootIds where enabledTargetIDs.contains(inherited) {
                ids.insert(inherited)
            }
        }
        return ids
    }

    func skillCount(forAgentId agentId: String) -> Int {
        agentSkillCounts[agentId] ?? 0
    }

    func projectSkillCount(forAgentId agentId: String) -> Int {
        agentProjectSkillCounts[agentId] ?? 0
    }

    func globalSkillCount(forAgentId agentId: String) -> Int {
        agentGlobalSkillCounts[agentId] ?? 0
    }

    func inheritedSkillCount(forAgentId agentId: String) -> Int {
        agentInheritedOnlyIDs[agentId]?.count ?? 0
    }

    /// Returns the inherited `SkillInstance` if `skill` is active in `target` via one of `target.inheritedRootIds`.
    func inheritedInstance(of skill: SkillRecord, for target: AgentTarget) -> SkillInstance? {
        guard !target.inheritedRootIds.isEmpty else { return nil }
        let allowedEnabledIds: Set<String> = isInheritedFromGlobal(skill)
            ? Set(settings.targets.filter(\.isEnabled).map(\.id))
            : enabledTargetIDs
        return skill.agentInstances.first {
            target.inheritedRootIds.contains($0.agentId)
                && allowedEnabledIds.contains($0.agentId)
                && $0.mountState.isMounted
                && !$0.mountState.isBroken
        }
    }

    func isSkillInheritedOnly(_ skill: SkillRecord, forAgentId agentId: String) -> Bool {
        agentInheritedOnlyIDs[agentId]?.contains(skill.id) ?? false
    }

    /// Switches to Global Scope and selects the given skill once the global scan finishes.
    func openInGlobal(skill: SkillRecord) {
        guard activeScope.isProject else {
            selectedSkillID = skill.name.rawValue
            return
        }
        switchScope(.global)
        if !activeScope.isProject {
            pendingSelectionIDAfterScan = skill.name.rawValue
        }
    }

    // MARK: - Startup & Watcher Lifecycle

    func startIfNeeded() {
        guard !hasStarted else { return }
        hasStarted = true

        // Load settings, profiles, and registered projects from ~/.skillx/
        if let loadedSettings = try? store.loadSettings() {
            settings = loadedSettings
        }
        if let loadedProfiles = try? store.loadProfiles() {
            profilesFile = loadedProfiles
        }
        if let loadedProjects = try? store.loadProjects() {
            projectsFile = loadedProjects
            if let lastKey = loadedProjects.lastActiveScopeKey,
               lastKey != "global",
               let ws = loadedProjects.projects.first(where: { $0.scopeKey == lastKey }) {
                let rootURL = ws.resolvedRootURL(homeDirectory: paths.homeDirectory)
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue {
                    activeScope = .project(ws)
                } else {
                    activeScope = .global
                }
            }
        }
        recomputeDerivedCaches()

        Task {
            self.isGitAvailable = await coordinator.gitService.isGitAvailable()
        }

        rescan()
        startWatcher()
    }

    func rescan(forceRefreshGlobalSnapshot: Bool = false) {
        scanGeneration &+= 1
        let generation = scanGeneration
        activeScanTask?.cancel()
        isScanning = true

        if !isGitAvailable {
            Task {
                self.isGitAvailable = await coordinator.gitService.isGitAvailable(forceRefresh: true)
            }
        }

        let scopeSnapshot = activeScope
        let globalTargetsSnapshot = settings.targets
        let cachedGlobal = forceRefreshGlobalSnapshot ? [] : cachedGlobalSkills
        let scannerRef = scanner
        let estimatorRef = tokenEstimator
        let queue = scanQueue

        activeScanTask = Task { [weak self] in
            switch scopeSnapshot {
            case .global:
                let (scanResult, budgets): (ScanResult, [AgentTokenBreakdown]) = await withCheckedContinuation { cont in
                    queue.async {
                        let scan = scannerRef.scan(targets: globalTargetsSnapshot)
                        let est = estimatorRef.estimatePerAgent(skills: scan.skills, targets: globalTargetsSnapshot)
                        cont.resume(returning: (scan, est))
                    }
                }
                guard let self, self.scanGeneration == generation, !Task.isCancelled else { return }
                self.cachedGlobalSkills = scanResult.skills
                self.globalLockfileErrors = scanResult.lockfileErrors
                self.globalSkillXCount = scanResult.skills.filter { $0.ownership.isSkillXManaged }.count
                self.globalAgentKitCount = scanResult.skills.filter { $0.ownership.isAgentKit }.count
                self.skills = scanResult.skills
                self.availableLibrarySkills = []
                self.lockfileErrors = scanResult.lockfileErrors
                self.escapedAgentRootErrors = []
                self.agentTokenBreakdowns = budgets
                self.effectiveProjectTokenBreakdowns = []
                self.isCurrentProjectGitRepo = false
                self.currentProjectGitBranch = nil
                self.lastScannedAt = scanResult.scannedAt
                self.lastScanDurationMs = scanResult.durationMs
                self.recomputeDerivedCaches()
                self.recomputeFilteredSkills()
                self.isScanning = false
                self.ensureValidSelectionAfterScan()

            case .project(let workspace):
                let output: (globalSkills: [SkillRecord], globalLockErrors: [LockfileError]?, projectScan: ProjectScanResult, effectiveBudgets: [EffectiveAgentTokenBreakdown]) = await withCheckedContinuation { cont in
                    queue.async {
                        let globalSkills: [SkillRecord]
                        let globalLockErrors: [LockfileError]?
                        if cachedGlobal.isEmpty {
                            let gScan = scannerRef.scan(targets: globalTargetsSnapshot)
                            globalSkills = gScan.skills
                            globalLockErrors = gScan.lockfileErrors
                        } else {
                            globalSkills = cachedGlobal
                            globalLockErrors = nil
                        }
                        let globalNames = Set(globalSkills.filter { !$0.agentInstances.isEmpty }.map { $0.name.rawValue })
                        let projScan = scannerRef.scanProject(workspace: workspace, globalSkillNames: globalNames)
                        let eff = estimatorRef.estimateEffectiveProjectTotal(
                            globalSkills: globalSkills,
                            projectSkills: projScan.projectSkills,
                            globalTargets: globalTargetsSnapshot,
                            projectTargets: workspace.agentTargets
                        )
                        cont.resume(returning: (globalSkills, globalLockErrors, projScan, eff))
                    }
                }
                guard let self, self.scanGeneration == generation, !Task.isCancelled else { return }
                self.cachedGlobalSkills = output.globalSkills
                if let gErrors = output.globalLockErrors {
                    self.globalLockfileErrors = gErrors
                }
                self.globalSkillXCount = output.globalSkills.filter { $0.ownership.isSkillXManaged }.count
                self.globalAgentKitCount = output.globalSkills.filter { $0.ownership.isAgentKit }.count
                self.skills = output.projectScan.projectSkills
                self.availableLibrarySkills = output.projectScan.availableLibrarySkills
                self.lockfileErrors = output.projectScan.lockfileErrors
                self.escapedAgentRootErrors = output.projectScan.escapedAgentRootErrors
                self.effectiveProjectTokenBreakdowns = output.effectiveBudgets
                self.isCurrentProjectGitRepo = output.projectScan.isGitRepository
                self.currentProjectGitBranch = output.projectScan.gitBranch
                self.lastScannedAt = output.projectScan.scannedAt
                self.lastScanDurationMs = output.projectScan.durationMs
                self.recomputeDerivedCaches()
                self.recomputeFilteredSkills()
                self.isScanning = false
                self.ensureValidSelectionAfterScan()
            }
        }
    }

    private func ensureValidSelectionAfterScan() {
        if let pendingID = pendingSelectionIDAfterScan {
            pendingSelectionIDAfterScan = nil
            if skillsByID[pendingID] != nil {
                selectedSkillID = pendingID
                return
            }
        }
        if let currentID = selectedSkillID, skillsByID[currentID] == nil {
            selectedSkillID = filteredSkills.first?.id
        } else if selectedSkillID == nil {
            selectedSkillID = filteredSkills.first?.id
        }
    }

    private func watchedConfiguration() -> (urls: [URL], agentsDirectory: URL?, projectFilter: FSEventsWatcher.ProjectWatchFilter?) {
        switch activeScope {
        case .global:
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
            return (urls, paths.agentsDirectory, nil)

        case .project(let workspace):
            let projectRoot = RootPathValidator.canonicalize(workspace.resolvedRootURL(homeDirectory: paths.homeDirectory))
            var allowedPrefixes: [String] = []
            for target in workspace.agentTargets where target.isEnabled {
                if let validatedRel = try? RootPathValidator.validateProjectRelativeSkillsPath(target.relativeSkillsPath) {
                    allowedPrefixes.append(validatedRel)
                }
            }
            // Watch projectRoot directly — gated by strict ProjectWatchFilter so newly created
            // `.claude/skills` or `skills-lock.json` are caught immediately while source churn is dropped (Review #10).
            let urls: [URL] = [
                paths.libraryDirectory,
                paths.agentKitStateDirectory,
                projectRoot
            ]
            let filter = FSEventsWatcher.ProjectWatchFilter(
                canonicalProjectRoot: projectRoot.path,
                allowedRelativePrefixes: allowedPrefixes
            )
            return (urls, nil, filter)
        }
    }

    private func startWatcher() {
        watcherTask?.cancel()
        let config = watchedConfiguration()
        let stream = watcher.start(
            watching: config.urls,
            agentsDirectory: config.agentsDirectory,
            projectFilter: config.projectFilter
        )
        isWatcherLive = true

        watcherTask = Task { [weak self] in
            for await batch in stream {
                guard let self, !Task.isCancelled else { break }
                // Refresh global snapshot if external changes occurred outside active project root (Review #8)
                let shouldRefreshGlobal: Bool = {
                    guard let ws = self.activeScope.projectWorkspace else { return false }
                    let rootPrefix = RootPathValidator.canonicalize(ws.resolvedRootURL(homeDirectory: self.paths.homeDirectory)).path + "/"
                    return batch.paths.contains { !$0.hasPrefix(rootPrefix) }
                }()
                self.rescan(forceRefreshGlobalSnapshot: shouldRefreshGlobal)
            }
        }
    }

    private func rebindWatcherForCurrentScope() {
        let config = watchedConfiguration()
        watcher.rebindScope(
            paths: config.urls,
            agentsDirectory: config.agentsDirectory,
            projectFilter: config.projectFilter
        )
    }

    // MARK: - Scope Switching & Project Workspace Management

    func switchScope(_ newScope: SkillScope, bypassModalGuard: Bool = false) {
        guard bypassModalGuard || !isMutationModalOpen else { return }
        guard newScope.scopeKey != activeScope.scopeKey else { return }
        if case .project(let ws) = newScope {
            let rootURL = ws.resolvedRootURL(homeDirectory: paths.homeDirectory)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
                showToast(
                    title: "Project folder not found",
                    subtitle: "\(DesignTokens.shortenHomePath(ws.rootPath)) no longer exists on disk.",
                    isError: true
                )
                return
            }
        }

        activeScope = newScope
        // Clear previous scope's transient state immediately so stale data never flashes (Review #8)
        skills = []
        inheritedGlobalSkills = []
        availableLibrarySkills = []
        lockfileErrors = []
        escapedAgentRootErrors = []
        effectiveProjectTokenBreakdowns = []
        agentTokenBreakdowns = []
        selectedSkillHistory = []
        isCurrentProjectGitRepo = false
        currentProjectGitBranch = nil

        if sidebarSelection != .contextBudget {
            sidebarSelection = .allSkills
        }
        listFilterChip = .all
        searchText = ""
        selectedSkillID = nil
        selectedInspectorTab = .overview

        projectsFile.lastActiveScopeKey = newScope.scopeKey
        if case .project(let ws) = newScope,
           let idx = projectsFile.projects.firstIndex(where: { $0.id == ws.id }) {
            projectsFile.projects[idx].lastOpenedAt = Date()
        }
        try? store.saveProjects(projectsFile)

        recomputeDerivedCaches()
        recomputeFilteredSkills()
        rebindWatcherForCurrentScope()
        rescan()
    }

    func presentAddProjectPanel() {
        let panel = NSOpenPanel()
        panel.title = "Register Project Folder"
        panel.message = "Choose a local project repository to manage project-scope Agent Skills."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = false
        if panel.runModal() == .OK, let url = panel.url {
            addProject(url: url)
        }
    }

    func addProject(url: URL) {
        let existingPaths = projectsFile.projects.map(\.rootPath)
        do {
            let validated = try paths.rootValidator.validateProjectRoot(
                rawPath: url.path,
                againstExisting: existingPaths
            )
            let name = validated.lastPathComponent.isEmpty ? "Project" : validated.lastPathComponent
            let ws = ProjectWorkspace(
                name: name,
                rootPath: validated.path,
                addedAt: Date(),
                lastOpenedAt: Date()
            )
            projectsFile.projects.append(ws)
            projectsFile.projects.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            projectsFile.lastActiveScopeKey = ws.scopeKey
            try store.saveProjects(projectsFile)
            switchScope(.project(ws))
            showToast(title: "Added project '\(ws.name)'", subtitle: DesignTokens.shortenHomePath(ws.rootPath))
        } catch {
            showToast(title: "Cannot add project", subtitle: error.localizedDescription, isError: true)
        }
    }

    func updateProject(_ updated: ProjectWorkspace) {
        guard let idx = projectsFile.projects.firstIndex(where: { $0.id == updated.id }) else { return }
        projectsFile.projects[idx] = updated
        do {
            try store.saveProjects(projectsFile)
            if activeScope.projectWorkspace?.id == updated.id {
                activeScope = .project(updated)
                recomputeDerivedCaches()
                recomputeFilteredSkills()
                rebindWatcherForCurrentScope()
                rescan()
            }
            showToast(title: "Saved settings for '\(updated.name)'")
        } catch {
            showToast(title: "Failed to save project settings", subtitle: error.localizedDescription, isError: true)
        }
    }

    func removeProject(_ workspace: ProjectWorkspace) {
        projectsFile.projects.removeAll { $0.id == workspace.id }
        if editingProject?.id == workspace.id {
            editingProject = nil
        }
        if activeScope.projectWorkspace?.id == workspace.id {
            projectsFile.lastActiveScopeKey = "global"
            try? store.saveProjects(projectsFile)
            switchScope(.global, bypassModalGuard: true)
        } else {
            try? store.saveProjects(projectsFile)
        }
        showToast(title: "Removed '\(workspace.name)' from SkillX", subtitle: "Repository files on disk were not modified")
    }

    func updateSettings(_ newSettings: SkillXSettings) {
        do {
            try store.saveSettings(newSettings)
            settings = newSettings
            recomputeDerivedCaches()
            recomputeFilteredSkills()
            rebindWatcherForCurrentScope()
            rescan(forceRefreshGlobalSnapshot: true)
            showToast(title: "Settings saved", subtitle: "Updated configuration and watched directories")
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
        guard !activeScope.isProject else {
            requestProjectSafeDelete(skill: skill)
            return
        }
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
        let expectedScopeKey = activeScope.scopeKey
        Task.detached(priority: .userInitiated) {
            do {
                let op = SafeDeleteOperation(paths: pathsCopy)
                let plan = try op.plan(skillName: skillName, allTargets: targetsCopy)
                await MainActor.run { [weak self] in
                    guard let self, self.activeScope.scopeKey == expectedScopeKey else { return }
                    self.deleteSheetPlan = plan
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
        guard !activeScope.isProject, skill.ownership.isSkillXManaged, !skill.isProtected else { return }
        let pathsCopy = paths
        let targetsCopy = settings.targets
        let skillName = skill.name
        let expectedScopeKey = activeScope.scopeKey
        Task.detached(priority: .userInitiated) {
            do {
                let mounter = SymlinkMounter(paths: pathsCopy)
                let plan = try mounter.planDetach(skillName: skillName, allTargets: targetsCopy)
                await MainActor.run { [weak self] in
                    guard let self, self.activeScope.scopeKey == expectedScopeKey else { return }
                    if plan.preconditions.isEmpty {
                        self.showToast(title: "No mounted symlinks to detach", subtitle: "Skill only exists in ~/.skillx/library/.")
                    } else {
                        self.detachSheetPlan = plan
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

    // MARK: - Project-Scope Guarded Mutations

    func requestMountToProject(skillName: SkillName, preselectedAgentIds: Set<String>? = nil) {
        guard case .project(let ws) = activeScope else { return }
        guard !isLockfileGuardTripped else {
            showToast(title: "Mutations blocked", subtitle: "Project lockfile is unreadable (fail-closed).", isError: true)
            return
        }
        let defaultTargets: Set<String>
        if let preselectedAgentIds, !preselectedAgentIds.isEmpty {
            defaultTargets = preselectedAgentIds
        } else {
            let enabled = ws.agentTargets.filter(\.isEnabled).map(\.id)
            defaultTargets = Set(enabled.prefix(2))
        }
        mountToProjectContext = MountToProjectContext(
            skillName: skillName,
            workspace: ws,
            initialMode: ws.effectiveMountMode(defaults: settings),
            initialAutoGitExclude: ws.effectiveAutoGitExclude(defaults: settings),
            initialSelectedAgentIds: defaultTargets
        )
    }

    func executeMountToProject(_ plan: DryRunPlan, workspace: ProjectWorkspace) async -> Bool {
        activeMutationCount += 1
        defer { activeMutationCount -= 1 }

        do {
            try await coordinator.performMutation { paths, _ in
                let op = ProjectMountOperation(paths: paths)
                try op.executeMount(plan, workspace: workspace)
            }
            mountToProjectContext = nil
            if sidebarSelection == .availableInLibrary {
                sidebarSelection = .allSkills
            }
            rebindWatcherForCurrentScope()
            rescan()
            let modeDesc = (plan.projectMountMode == .personalSymlink)
                ? "Symlinked\(plan.autoGitExclude ? " + .git/info/exclude" : "")"
                : "Installed repo copy"
            showToast(
                title: "Mounted '\(plan.skillName.rawValue)' into \(workspace.name)",
                subtitle: "\(modeDesc) across \(plan.targetAgentIds.count) agent(s)"
            )
            return true
        } catch {
            showToast(title: "Mount to project failed", subtitle: error.localizedDescription, isError: true)
            return false
        }
    }

    func unmountPersonalFromProject(skill: SkillRecord, target: ProjectAgentTarget) {
        guard case .project(let ws) = activeScope else { return }
        guard !skill.isProtected else { return }
        let skillName = skill.name

        Task {
            activeMutationCount += 1
            defer { activeMutationCount -= 1 }
            do {
                let outcome: MountOutcome = try await coordinator.performMutation { paths, _ in
                    let op = ProjectMountOperation(paths: paths)
                    return try op.unmountPersonalSymlink(skillName: skillName, target: target, workspace: ws)
                }
                switch outcome {
                case .unmounted:
                    rescan()
                    showToast(
                        title: "Unmounted '\(skillName.rawValue)' from \(target.displayName)",
                        subtitle: "Removed symlink from \(ws.name)"
                    )
                case .alreadyInDesiredState:
                    rescan()
                case .conflictWithLocalCopy:
                    requestProjectSafeDelete(skill: skill)
                case .mounted:
                    rescan()
                }
            } catch {
                showToast(title: "Unmount failed", subtitle: error.localizedDescription, isError: true)
            }
        }
    }

    func requestPromoteToLibrary(skill: SkillRecord, sourceURL: URL? = nil) {
        guard case .project(let ws) = activeScope else { return }
        guard !skill.isProtected else {
            showToast(title: "Skill is read-only", subtitle: skill.ownership.displayLabel, isError: true)
            return
        }
        guard let src = sourceURL ?? skill.primarySourceURL else {
            showToast(title: "No readable project skill directory found", isError: true)
            return
        }
        promoteSheetContext = PromoteToLibraryContext(
            skillName: skill.name,
            sourceURL: src,
            workspace: ws
        )
    }

    func executePromoteToLibrary(_ plan: DryRunPlan, sourceProjectName: String) async -> Bool {
        activeMutationCount += 1
        defer { activeMutationCount -= 1 }
        let globalTargets = settings.targets
        do {
            try await coordinator.performMutation { paths, gitService in
                let op = PromoteToLibraryOperation(paths: paths)
                try await op.execute(
                    plan,
                    allGlobalTargets: globalTargets,
                    gitService: gitService,
                    sourceProjectName: sourceProjectName
                )
            }
            promoteSheetContext = nil
            rescan(forceRefreshGlobalSnapshot: true)
            showToast(
                title: "Promoted '\(plan.skillName.rawValue)' to Global Library",
                subtitle: "Committed snapshot in ~/.skillx/library/ · project files untouched"
            )
            return true
        } catch {
            showToast(title: "Promote to Library failed", subtitle: error.localizedDescription, isError: true)
            return false
        }
    }

    func requestIntraProjectSync(
        skill: SkillRecord,
        preferredSourceAgentId: String? = nil,
        preferredDestinationIds: Set<String>? = nil
    ) {
        guard case .project(let ws) = activeScope else { return }
        guard !skill.isProtected else {
            showToast(title: "Skill is read-only", subtitle: skill.ownership.displayLabel, isError: true)
            return
        }
        guard !isLockfileGuardTripped else {
            showToast(title: "Mutations blocked", subtitle: "Project lockfile is unreadable (fail-closed).", isError: true)
            return
        }
        let mountedValid = skill.agentInstances.filter { $0.mountState.isMounted && !$0.mountState.isBroken }
        guard let firstSource = preferredSourceAgentId ?? mountedValid.first?.agentId else {
            showToast(title: "No mounted source directory to sync from", isError: true)
            return
        }
        let defaultDests: Set<String>
        if let preferredDestinationIds {
            defaultDests = preferredDestinationIds.subtracting([firstSource])
        } else {
            let otherMounted = Set(mountedValid.map(\.agentId)).subtracting([firstSource])
            if !otherMounted.isEmpty {
                defaultDests = otherMounted
            } else {
                let firstOther = ws.agentTargets.first(where: { $0.isEnabled && $0.id != firstSource })?.id
                defaultDests = firstOther.map { [$0] } ?? []
            }
        }
        intraProjectSyncContext = IntraProjectSyncContext(
            skill: skill,
            workspace: ws,
            initialSourceAgentId: firstSource,
            initialDestinationAgentIds: defaultDests,
            initialSyncMode: ws.effectiveSyncMode(defaults: settings)
        )
    }

    func executeIntraProjectSync(_ plan: DryRunPlan, workspace: ProjectWorkspace) async -> Bool {
        activeMutationCount += 1
        defer { activeMutationCount -= 1 }
        do {
            try await coordinator.performMutation { paths, _ in
                let op = IntraProjectSyncOperation(paths: paths)
                try op.execute(plan, workspace: workspace)
            }
            intraProjectSyncContext = nil
            rebindWatcherForCurrentScope()
            rescan()
            let modeLabel = (plan.projectSyncMode == .relativeSymlink) ? "Relative Symlink" : "Copy"
            showToast(
                title: "Synced '\(plan.skillName.rawValue)' inside \(workspace.name)",
                subtitle: "\(modeLabel) across \(plan.targetAgentIds.count) destination agent(s)"
            )
            return true
        } catch {
            showToast(title: "Intra-project sync failed", subtitle: error.localizedDescription, isError: true)
            return false
        }
    }

    func requestProjectSafeDelete(skill: SkillRecord) {
        guard case .project(let ws) = activeScope else { return }
        guard !skill.isProtected else {
            showToast(title: "Skill is read-only", subtitle: skill.ownership.displayLabel, isError: true)
            return
        }
        guard !isLockfileGuardTripped else {
            showToast(title: "Mutations blocked", subtitle: "Project lockfile is unreadable (fail-closed).", isError: true)
            return
        }
        let pathsCopy = paths
        let skillName = skill.name
        let expectedScopeKey = ws.scopeKey
        Task.detached(priority: .userInitiated) {
            do {
                let op = SafeDeleteOperation(paths: pathsCopy)
                let plan = try op.planProjectDelete(skillName: skillName, workspace: ws)
                await MainActor.run { [weak self] in
                    guard let self, self.activeScope.scopeKey == expectedScopeKey else { return }
                    self.projectDeleteSheetContext = ProjectDeleteSheetContext(plan: plan, workspace: ws)
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.showToast(title: "Cannot remove '\(skillName.rawValue)'", subtitle: error.localizedDescription, isError: true)
                }
            }
        }
    }

    func executeProjectSafeDelete(_ context: ProjectDeleteSheetContext) async -> Bool {
        activeMutationCount += 1
        defer { activeMutationCount -= 1 }
        let plan = context.plan
        let ws = context.workspace
        do {
            try await coordinator.performMutation { paths, _ in
                let op = SafeDeleteOperation(paths: paths)
                try op.executeProjectDelete(plan, workspace: ws)
            }
            projectDeleteSheetContext = nil
            rescan()
            showToast(
                title: "Removed '\(plan.skillName.rawValue)' from \(ws.name)",
                subtitle: "Global ~/.skillx/library/ and other projects were untouched"
            )
            return true
        } catch {
            showToast(title: "Remove from project failed", subtitle: error.localizedDescription, isError: true)
            return false
        }
    }

    // MARK: - Profile Operations

    func switchProfile(_ profile: SkillProfile) {
        guard !isMutationModalOpen else { return }
        guard !isGlobalLockfileGuardTripped else {
            showToast(title: "Profile switch blocked", subtitle: "Global external lockfile is unreadable.", isError: true)
            return
        }

        let currentGlobalSkills = cachedGlobalSkills.isEmpty ? skills : cachedGlobalSkills
        let targets = settings.targets

        Task {
            activeMutationCount += 1
            defer { activeMutationCount -= 1 }

            do {
                let result: ProfileSwitchResult = try await coordinator.performMutation { paths, _ in
                    let switcher = ProfileSwitcher(paths: paths)
                    return try switcher.applyProfile(profile, skills: currentGlobalSkills, targets: targets)
                }
                if let reloaded = try? store.loadProfiles() {
                    profilesFile = reloaded
                }
                rescan(forceRefreshGlobalSnapshot: true)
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
