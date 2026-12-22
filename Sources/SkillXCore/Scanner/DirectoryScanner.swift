import Foundation
import CryptoKit
import Darwin
import os

/// Read-only filesystem discovery engine for Agent Skills across all configured `AgentTarget`
/// roots and `~/.skillx/library/` (Red-Team F2/F5/F7/F8/F9/F12/F14).
public struct DirectoryScanner: Sendable {
    public let paths: SkillXPaths
    public let parser: FrontmatterParser
    public let driftAnalyzer: DriftAnalyzer
    public let tokenEstimator: TokenEstimator

    public static let maxTreeDepth = 12
    public static let maxTreeEntries = 1_500

    public static let executableExtensions: Set<String> = [
        "sh", "bash", "zsh", "py", "rb", "js", "mjs", "ts", "command", "scpt", "applescript"
    ]

    public static let ignoredTreeDirectories: Set<String> = [
        ".git", "node_modules", ".venv", "__pycache__"
    ]

    public init(
        paths: SkillXPaths,
        parser: FrontmatterParser = FrontmatterParser(),
        driftAnalyzer: DriftAnalyzer = DriftAnalyzer(),
        tokenEstimator: TokenEstimator = TokenEstimator()
    ) {
        self.paths = paths
        self.parser = parser
        self.driftAnalyzer = driftAnalyzer
        self.tokenEstimator = tokenEstimator
    }

    // MARK: - Full Read-Only Scan

    /// Scans `~/.skillx/library/` and all enabled `AgentTarget` directories.
    /// Strictly read-only: never creates, modifies, or deletes files.
    /// Uses single-pass parallel inspection deduplicated by canonical directory path for `< 300ms` full scans.
    public func scan(
        targets: [AgentTarget],
        customDetectors: [any OwnershipDetector]? = nil
    ) -> ScanResult {
        let start = CFAbsoluteTimeGetCurrent()
        let resolver = customDetectors.map { CompositeOwnershipResolver(detectors: $0) }
            ?? CompositeOwnershipResolver.standard(paths: paths)

        // 1. Lightweight directory listing phase (no file reads yet)
        var slots: [DiscoveredSlot] = []
        if FileManager.default.fileExists(atPath: paths.libraryDirectory.path) {
            slots.append(contentsOf: discoverSlots(
                in: paths.libraryDirectory,
                agentId: SkillRecord.libraryAgentId,
                agentDisplayName: "SkillX Library",
                isLibraryRoot: true
            ))
        }

        let validator = paths.rootValidator
        for target in targets where target.isEnabled {
            guard let rootURL = try? validator.validate(rawPath: target.skillsPath) else {
                continue
            }
            guard FileManager.default.fileExists(atPath: rootURL.path) else {
                continue
            }
            slots.append(contentsOf: discoverSlots(
                in: rootURL,
                agentId: target.id,
                agentDisplayName: target.displayName,
                isLibraryRoot: false
            ))
        }

        // 2. Deduplicate unique canonical skill directories and inspect them in parallel (1 single walk per unique dir!)
        var uniqueDirs: [String: (url: URL, expectedName: String)] = [:]
        for slot in slots where !slot.isBrokenSymlink {
            if let resolved = slot.resolvedPath, uniqueDirs[resolved.path] == nil {
                uniqueDirs[resolved.path] = (resolved, slot.skillName.rawValue)
            }
        }
        let workList = Array(uniqueDirs.values)
        let inspectedLock = OSAllocatedUnfairLock(initialState: [String: InspectedDirectory]())
        let parserCopy = parser

        DispatchQueue.concurrentPerform(iterations: workList.count) { idx in
            let item = workList[idx]
            if let inspected = Self.inspectDirectorySinglePass(
                at: item.url,
                expectedDirectoryName: item.expectedName,
                parser: parserCopy
            ) {
                inspectedLock.withLock { map in
                    map[item.url.path] = inspected
                }
            }
        }

        let inspectedByCanonical = inspectedLock.withLock { $0 }
        let manifestCacheByCanonical: [String: [String: String]] = inspectedByCanonical.mapValues(\.fileHashes)

        // Filter out non-skill folders (no SKILL.md) while keeping broken symlinks so they surface as Health Issues
        let validSlots = slots.filter { slot in
            if slot.isBrokenSymlink { return true }
            guard let resolved = slot.resolvedPath else { return false }
            return inspectedByCanonical[resolved.path] != nil
        }

        // 3. Classify ownership across all entries (including reverse-symlink pass)
        let contexts = validSlots.map { slot in
            OwnershipContext(
                skillName: slot.skillName,
                instancePath: slot.path,
                resolvedPath: slot.resolvedPath,
                rootPath: slot.rootPath,
                isSymlink: slot.isSymlink,
                libraryDirectory: paths.libraryDirectory
            )
        }
        let ownershipOutput = resolver.resolveAll(contexts)

        // 4. Build SkillInstances grouped by validated SkillName
        var instancesBySkill: [SkillName: [SkillInstance]] = [:]
        var libraryPathBySkill: [SkillName: URL] = [:]

        for slot in validSlots {
            let tier = ownershipOutput.tiersByInstancePath[slot.path.path] ?? .unmanagedLocal
            if slot.isLibraryRoot {
                libraryPathBySkill[slot.skillName] = slot.path
            }

            let mountState: MountState
            if slot.isBrokenSymlink {
                mountState = .brokenSymlink(target: slot.symlinkRawDestination ?? "")
            } else if slot.isSymlink, let resolved = slot.resolvedPath {
                mountState = .symlink(target: resolved)
            } else if tier.isAgentKit {
                mountState = .agentKitCopy
            } else {
                mountState = .copy
            }

            let inspected = slot.resolvedPath.flatMap { inspectedByCanonical[$0.path] }
            let instance = SkillInstance(
                agentId: slot.agentId,
                agentDisplayName: slot.agentDisplayName,
                path: slot.path,
                resolvedPath: slot.resolvedPath,
                mountState: mountState,
                ownership: tier,
                skillMDHash: inspected?.skillMDHash,
                treeHash: inspected?.treeHash,
                modifiedAt: inspected?.modifiedAt,
                diskBytes: inspected?.diskBytes ?? 0,
                hasSensitiveFiles: !(inspected?.sensitiveFiles.isEmpty ?? true),
                sensitiveFiles: inspected?.sensitiveFiles ?? [],
                frontmatter: inspected?.frontmatter
            )
            instancesBySkill[slot.skillName, default: []].append(instance)
        }

        // 5. Merge into sorted [SkillRecord]
        var records: [SkillRecord] = []
        records.reserveCapacity(instancesBySkill.count)

        for (skillName, allInstances) in instancesBySkill {
            let sortedByPrecedence = allInstances.sorted {
                $0.ownership.aggregationPrecedence > $1.ownership.aggregationPrecedence
            }
            let recordOwnership = sortedByPrecedence.first?.ownership ?? .unmanagedLocal

            let agentOnlyInstances = allInstances
                .filter { $0.agentId != SkillRecord.libraryAgentId }
                .sorted { $0.agentDisplayName < $1.agentDisplayName }

            let libInstance = allInstances.first { $0.agentId == SkillRecord.libraryAgentId }
            let primaryFrontmatter = libInstance?.frontmatter
                ?? agentOnlyInstances.first(where: { $0.frontmatter != nil })?.frontmatter

            let displayName = primaryFrontmatter?.name ?? skillName.rawValue
            let description = primaryFrontmatter?.description ?? ""
            let version = primaryFrontmatter?.version

            // Skip drift tracking for AgentKit (`ak-*`) and System Built-in skills (read-only, no sync actions)
            let drift: DriftSummary
            if recordOwnership.skipsDriftTracking {
                drift = DriftSummary(isDrifted: false, differingSiblingFiles: [])
            } else {
                drift = driftAnalyzer.analyzeDrift(
                    instances: allInstances,
                    precomputedManifests: manifestCacheByCanonical
                )
            }

            var findings: [SkillHealthFinding] = []
            if let fmFindings = primaryFrontmatter?.validationFindings {
                findings.append(contentsOf: fmFindings)
            } else {
                findings.append(SkillHealthFinding(
                    severity: .error,
                    code: "skillmd.missing",
                    message: "No readable SKILL.md found."
                ))
            }
            for inst in agentOnlyInstances {
                if case .brokenSymlink(let target) = inst.mountState {
                    findings.append(SkillHealthFinding(
                        severity: .error,
                        code: "symlink.broken",
                        message: "Broken symlink in \(inst.agentDisplayName) -> \(target)",
                        agentId: inst.agentId
                    ))
                }
            }
            if drift.isDrifted {
                let extra = drift.differingSiblingFiles.isEmpty
                    ? ""
                    : " (\(drift.differingSiblingFiles.count) file(s) differ)"
                findings.append(SkillHealthFinding(
                    severity: .warning,
                    code: "content.drifted",
                    message: "Content diverged across mounted directories\(extra)."
                ))
            }

            // Detect redundant direct + inherited mounts (e.g. mounted in both Codex and Agents Shared)
            let mountedAgentIds = Set(
                agentOnlyInstances
                    .filter { $0.mountState.isMounted && !$0.mountState.isBroken }
                    .map(\.agentId)
            )
            for target in targets where target.isEnabled && !target.inheritedRootIds.isEmpty {
                guard mountedAgentIds.contains(target.id) else { continue }
                for inheritedId in target.inheritedRootIds where mountedAgentIds.contains(inheritedId) {
                    let sharedName = targets.first(where: { $0.id == inheritedId })?.displayName ?? inheritedId
                    findings.append(SkillHealthFinding(
                        severity: .info,
                        code: "mount.redundant_with_shared",
                        message: "Mounted in both \(target.displayName) and \(sharedName). \(target.displayName) reads \(sharedName) automatically, so the duplicate mount in \(target.skillsPath) is optional.",
                        agentId: target.id
                    ))
                }
            }

            let sensitiveUnion = Array(Set(allInstances.flatMap(\.sensitiveFiles))).sorted()
            let tokens = tokenEstimator.estimateSkillTokens(name: displayName, description: description)

            var seenCanonical = Set<String>()
            var totalBytes: Int64 = 0
            for inst in allInstances where !inst.mountState.isBroken {
                let canon = RootPathValidator.canonicalize(inst.resolvedPath ?? inst.path).path
                if seenCanonical.insert(canon).inserted {
                    totalBytes += inst.diskBytes
                }
            }

            records.append(SkillRecord(
                name: skillName,
                displayName: displayName,
                description: description,
                version: version,
                ownership: recordOwnership,
                libraryPath: libraryPathBySkill[skillName],
                instances: agentOnlyInstances,
                isDrifted: drift.isDrifted,
                differingSiblingFiles: drift.differingSiblingFiles,
                healthFindings: findings,
                estimatedMetadataTokens: tokens,
                totalDiskBytes: totalBytes,
                hasSensitiveFiles: !sensitiveUnion.isEmpty,
                sensitiveFiles: sensitiveUnion,
                frontmatter: primaryFrontmatter
            ))
        }

        records.sort { $0.name < $1.name }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return ScanResult(
            skills: records,
            lockfileErrors: ownershipOutput.lockfileErrors,
            scannedAt: Date(),
            durationMs: elapsedMs
        )
    }

    // MARK: - Project-Scope Read-Only Scan (Red-Team S1 / F2)

    /// Scans a manually registered `ProjectWorkspace`'s enabled project-relative agent roots
    /// without merging `~/.skillx/library/` slots into project instances (preventing ownership,
    /// drift, and `primarySourceURL` corruption — Red-Team F2).
    public func scanProject(
        workspace: ProjectWorkspace,
        globalSkillNames: Set<String> = [],
        includeAvailableLibrary: Bool = true
    ) -> ProjectScanResult {
        let start = CFAbsoluteTimeGetCurrent()
        let fm = FileManager.default
        let projectRoot = workspace.resolvedRootURL(homeDirectory: paths.homeDirectory)
        let canonicalProject = RootPathValidator.canonicalize(projectRoot)
        let projectPrefix = canonicalProject.path.hasSuffix("/") ? canonicalProject.path : canonicalProject.path + "/"
        let canonicalLibrary = RootPathValidator.canonicalize(paths.libraryDirectory).path
        let canonicalLibraryPrefix = canonicalLibrary.hasSuffix("/") ? canonicalLibrary : canonicalLibrary + "/"

        let resolver = CompositeOwnershipResolver.forScope(.project(workspace), paths: paths)
        let repoInfo = GitProjectHelper.resolveRepository(for: canonicalProject)
        let isGitRepo = (repoInfo != nil)

        // 1. Discover slots strictly inside verified project agent roots (Red-Team S1)
        var slots: [DiscoveredSlot] = []
        var escapedErrors: [String] = []
        for target in workspace.agentTargets where target.isEnabled {
            guard (try? RootPathValidator.validateProjectRelativeSkillsPath(target.relativeSkillsPath)) != nil else {
                continue
            }
            let unresolved = target.unresolvedURL(projectRoot: canonicalProject)
            guard fm.fileExists(atPath: unresolved.path) else {
                continue
            }
            do {
                let verifiedRoot = try PreflightGuard.verifyProjectAgentRoot(unresolved, inside: canonicalProject)
                slots.append(contentsOf: discoverSlots(
                    in: verifiedRoot,
                    agentId: target.id,
                    agentDisplayName: target.displayName,
                    isLibraryRoot: false
                ))
            } catch {
                escapedErrors.append(error.localizedDescription)
            }
        }

        // 2. Single-pass parallel directory inspection deduplicated by canonical path
        var uniqueDirs: [String: (url: URL, expectedName: String)] = [:]
        for slot in slots where !slot.isBrokenSymlink {
            if let resolved = slot.resolvedPath, uniqueDirs[resolved.path] == nil {
                uniqueDirs[resolved.path] = (resolved, slot.skillName.rawValue)
            }
        }
        let workList = Array(uniqueDirs.values)
        let inspectedLock = OSAllocatedUnfairLock(initialState: [String: InspectedDirectory]())
        let parserCopy = parser
        DispatchQueue.concurrentPerform(iterations: workList.count) { idx in
            let item = workList[idx]
            if let inspected = Self.inspectDirectorySinglePass(
                at: item.url,
                expectedDirectoryName: item.expectedName,
                parser: parserCopy
            ) {
                inspectedLock.withLock { map in
                    map[item.url.path] = inspected
                }
            }
        }
        let inspectedByCanonical = inspectedLock.withLock { $0 }
        let manifestCacheByCanonical = inspectedByCanonical.mapValues(\.fileHashes)

        let validSlots = slots.filter { slot in
            if slot.isBrokenSymlink { return true }
            guard let resolved = slot.resolvedPath else { return false }
            return inspectedByCanonical[resolved.path] != nil
        }

        // 3. Batch-probe Git tracking state for all discovered project skill paths (1 fast pass)
        var relPathBySlotPath: [String: String] = [:]
        var allRelPaths: [String] = []
        for slot in validSlots {
            let slotPath = slot.path.standardizedFileURL.path
            if slotPath.hasPrefix(projectPrefix) {
                let rel = String(slotPath.dropFirst(projectPrefix.count))
                relPathBySlotPath[slotPath] = rel
                allRelPaths.append(rel)
            }
        }
        let gitStateByRelPath: [String: GitTrackingState] = isGitRepo
            ? GitProjectHelper.inspectGitStates(projectRoot: canonicalProject, relativePaths: allRelPaths)
            : [:]

        // 4. Classify ownership strictly within project scope
        let contexts = validSlots.map { slot in
            OwnershipContext(
                skillName: slot.skillName,
                instancePath: slot.path,
                resolvedPath: slot.resolvedPath,
                rootPath: slot.rootPath,
                isSymlink: slot.isSymlink,
                libraryDirectory: paths.libraryDirectory
            )
        }
        let ownershipOutput = resolver.resolveAll(contexts)

        // 5. Group project instances by SkillName
        var instancesBySkill: [SkillName: [SkillInstance]] = [:]
        for slot in validSlots {
            let tier = ownershipOutput.tiersByInstancePath[slot.path.path] ?? .unmanagedLocal
            let mountState: MountState
            if slot.isBrokenSymlink {
                mountState = .brokenSymlink(target: slot.symlinkRawDestination ?? "")
            } else if slot.isSymlink, let resolved = slot.resolvedPath {
                if let rawDest = slot.symlinkRawDestination, !rawDest.hasPrefix("/") {
                    mountState = .relativeSymlink(rawTarget: rawDest, resolved: resolved)
                } else {
                    mountState = .symlink(target: resolved)
                }
            } else if tier.isAgentKit {
                mountState = .agentKitCopy
            } else {
                mountState = .copy
            }

            let slotPath = slot.path.standardizedFileURL.path
            let gitState: GitTrackingState = isGitRepo
                ? (relPathBySlotPath[slotPath].flatMap { gitStateByRelPath[$0] } ?? .unknown)
                : .nonGitRepo

            let inspected = slot.resolvedPath.flatMap { inspectedByCanonical[$0.path] }
            let instance = SkillInstance(
                agentId: slot.agentId,
                agentDisplayName: slot.agentDisplayName,
                path: slot.path,
                resolvedPath: slot.resolvedPath,
                mountState: mountState,
                ownership: tier,
                skillMDHash: inspected?.skillMDHash,
                treeHash: inspected?.treeHash,
                modifiedAt: inspected?.modifiedAt,
                diskBytes: inspected?.diskBytes ?? 0,
                hasSensitiveFiles: !(inspected?.sensitiveFiles.isEmpty ?? true),
                sensitiveFiles: inspected?.sensitiveFiles ?? [],
                frontmatter: inspected?.frontmatter,
                scopeKey: workspace.scopeKey,
                gitTrackingState: gitState
            )
            instancesBySkill[slot.skillName, default: []].append(instance)
        }

        // 6. Build project SkillRecords
        var projectRecords: [SkillRecord] = []
        projectRecords.reserveCapacity(instancesBySkill.count)

        for (skillName, projInstances) in instancesBySkill {
            let sortedByPrecedence = projInstances.sorted {
                $0.ownership.aggregationPrecedence > $1.ownership.aggregationPrecedence
            }
            let recordOwnership = sortedByPrecedence.first?.ownership ?? .unmanagedLocal
            let sortedInstances = projInstances.sorted { $0.agentDisplayName < $1.agentDisplayName }
            let primaryFrontmatter = sortedInstances.first(where: { $0.frontmatter != nil })?.frontmatter

            let displayName = primaryFrontmatter?.name ?? skillName.rawValue
            let description = primaryFrontmatter?.description ?? ""
            let version = primaryFrontmatter?.version

            let drift: DriftSummary
            if recordOwnership.skipsDriftTracking {
                drift = DriftSummary(isDrifted: false, differingSiblingFiles: [])
            } else {
                drift = driftAnalyzer.analyzeDrift(
                    instances: sortedInstances,
                    precomputedManifests: manifestCacheByCanonical
                )
            }

            var findings: [SkillHealthFinding] = []
            if let fmFindings = primaryFrontmatter?.validationFindings {
                findings.append(contentsOf: fmFindings)
            } else {
                findings.append(SkillHealthFinding(
                    severity: .error,
                    code: "skillmd.missing",
                    message: "No readable SKILL.md found."
                ))
            }

            for inst in sortedInstances {
                if case .brokenSymlink(let target) = inst.mountState {
                    findings.append(SkillHealthFinding(
                        severity: .error,
                        code: "symlink.broken",
                        message: "Broken symlink in \(inst.agentDisplayName) -> \(target)",
                        agentId: inst.agentId
                    ))
                }
                // Warn if a personal symlink to ~/.skillx/library/ is untracked (not excluded) inside a Git repo
                if isGitRepo,
                   case .symlink(let target) = inst.mountState,
                   RootPathValidator.canonicalize(target).path.hasPrefix(canonicalLibraryPrefix),
                   inst.gitTrackingState == .untracked {
                    findings.append(SkillHealthFinding(
                        severity: .warning,
                        code: "symlink.unexcluded_in_git",
                        message: "Personal library symlink in \(inst.agentDisplayName) is untracked in Git. Add to .git/info/exclude to avoid committing host-local paths.",
                        agentId: inst.agentId
                    ))
                }
            }

            if drift.isDrifted {
                let extra = drift.differingSiblingFiles.isEmpty
                    ? ""
                    : " (\(drift.differingSiblingFiles.count) file(s) differ)"
                findings.append(SkillHealthFinding(
                    severity: .warning,
                    code: "content.drifted",
                    message: "Content diverged across project agent directories\(extra)."
                ))
            }

            let shadowsGlobal = globalSkillNames.contains(skillName.rawValue)
            if shadowsGlobal {
                findings.append(SkillHealthFinding(
                    severity: .info,
                    code: "project.shadows_global",
                    message: "Overrides global skill '\(skillName.rawValue)' when agents run inside \(workspace.name)."
                ))
            }

            let mountedAgentIds = Set(
                sortedInstances
                    .filter { $0.mountState.isMounted && !$0.mountState.isBroken }
                    .map(\.agentId)
            )
            for target in workspace.agentTargets where target.isEnabled && !target.inheritedRootIds.isEmpty {
                guard mountedAgentIds.contains(target.id) else { continue }
                for inheritedId in target.inheritedRootIds where mountedAgentIds.contains(inheritedId) {
                    let sharedName = workspace.agentTargets.first(where: { $0.id == inheritedId })?.displayName ?? inheritedId
                    findings.append(SkillHealthFinding(
                        severity: .info,
                        code: "mount.redundant_with_shared",
                        message: "Mounted in both \(target.displayName) and \(sharedName). \(target.displayName) reads \(sharedName) automatically.",
                        agentId: target.id
                    ))
                }
            }

            let sensitiveUnion = Array(Set(sortedInstances.flatMap(\.sensitiveFiles))).sorted()
            let tokens = tokenEstimator.estimateSkillTokens(name: displayName, description: description)
            var seenCanonical = Set<String>()
            var totalBytes: Int64 = 0
            for inst in sortedInstances where !inst.mountState.isBroken {
                let canon = RootPathValidator.canonicalize(inst.resolvedPath ?? inst.path).path
                if seenCanonical.insert(canon).inserted {
                    totalBytes += inst.diskBytes
                }
            }

            // Summarize Git state across instances: tracked > untracked > ignoredOrExcluded > nonGitRepo
            let gitSummary: GitTrackingState = {
                if !isGitRepo { return .nonGitRepo }
                let states = Set(sortedInstances.map(\.gitTrackingState))
                if states.contains(.tracked) { return .tracked }
                if states.contains(.untracked) { return .untracked }
                if states.contains(.ignoredOrExcluded) { return .ignoredOrExcluded }
                return .unknown
            }()

            // Only attach `libraryPath` when this skill is actually mounted from ~/.skillx/library/ (Red-Team F2)
            let mountedLibPath: URL? = sortedInstances.contains(where: {
                $0.ownership.isSkillXManaged && !$0.mountState.isBroken
            }) ? paths.libraryDirectory.appendingPathComponent(skillName.rawValue, isDirectory: true) : nil

            projectRecords.append(SkillRecord(
                name: skillName,
                displayName: displayName,
                description: description,
                version: version,
                ownership: recordOwnership,
                libraryPath: mountedLibPath,
                instances: sortedInstances,
                isDrifted: drift.isDrifted,
                differingSiblingFiles: drift.differingSiblingFiles,
                healthFindings: findings,
                estimatedMetadataTokens: tokens,
                totalDiskBytes: totalBytes,
                hasSensitiveFiles: !sensitiveUnion.isEmpty,
                sensitiveFiles: sensitiveUnion,
                frontmatter: primaryFrontmatter,
                scopeKey: workspace.scopeKey,
                shadowsGlobalSkill: shadowsGlobal,
                isAvailableFromLibraryOnly: false,
                gitTrackingSummary: gitSummary
            ))
        }
        projectRecords.sort { $0.name < $1.name }

        // 7. Separately discover unmounted skills in `~/.skillx/library/` for "Available to Mount" (Red-Team F2)
        var availableLibraryRecords: [SkillRecord] = []
        if includeAvailableLibrary && fm.fileExists(atPath: paths.libraryDirectory.path) {
            let presentNames = Set(projectRecords.map(\.name))
            let libSlots = discoverSlots(
                in: paths.libraryDirectory,
                agentId: SkillRecord.libraryAgentId,
                agentDisplayName: "SkillX Library",
                isLibraryRoot: true
            ).filter { !presentNames.contains($0.skillName) && !$0.isBrokenSymlink }

            let libInspectedLock = OSAllocatedUnfairLock(initialState: [String: InspectedDirectory]())
            DispatchQueue.concurrentPerform(iterations: libSlots.count) { idx in
                let slot = libSlots[idx]
                if let resolved = slot.resolvedPath,
                   let inspected = Self.inspectDirectorySinglePass(
                       at: resolved,
                       expectedDirectoryName: slot.skillName.rawValue,
                       parser: parserCopy
                   ) {
                    libInspectedLock.withLock { $0[resolved.path] = inspected }
                }
            }
            let libInspectedMap = libInspectedLock.withLock { $0 }

            for slot in libSlots {
                guard let resolved = slot.resolvedPath,
                      let inspected = libInspectedMap[resolved.path] else { continue }
                let displayName = inspected.frontmatter?.name ?? slot.skillName.rawValue
                let description = inspected.frontmatter?.description ?? ""
                let tokens = tokenEstimator.estimateSkillTokens(name: displayName, description: description)
                availableLibraryRecords.append(SkillRecord(
                    name: slot.skillName,
                    displayName: displayName,
                    description: description,
                    version: inspected.frontmatter?.version,
                    ownership: .skillXLibrary,
                    libraryPath: slot.path,
                    instances: [],
                    isDrifted: false,
                    differingSiblingFiles: [],
                    healthFindings: inspected.frontmatter?.validationFindings ?? [],
                    estimatedMetadataTokens: tokens,
                    totalDiskBytes: inspected.diskBytes,
                    hasSensitiveFiles: !inspected.sensitiveFiles.isEmpty,
                    sensitiveFiles: inspected.sensitiveFiles,
                    frontmatter: inspected.frontmatter,
                    scopeKey: workspace.scopeKey,
                    shadowsGlobalSkill: false,
                    isAvailableFromLibraryOnly: true,
                    gitTrackingSummary: .nonGitRepo
                ))
            }
            availableLibraryRecords.sort { $0.name < $1.name }
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return ProjectScanResult(
            projectSkills: projectRecords,
            availableLibrarySkills: availableLibraryRecords,
            lockfileErrors: ownershipOutput.lockfileErrors,
            isGitRepository: isGitRepo,
            gitBranch: repoInfo?.currentBranch,
            escapedAgentRootErrors: escapedErrors,
            scannedAt: Date(),
            durationMs: elapsedMs
        )
    }

    // MARK: - Lazy Directory Tree Builder (Red-Team F5/F12)

    public func buildFileTree(at rootURL: URL) -> SkillFileNode {
        let canonicalRoot = RootPathValidator.canonicalize(rootURL)
        let canonicalRootPrefix = canonicalRoot.path.hasSuffix("/")
            ? canonicalRoot.path
            : canonicalRoot.path + "/"
        var visited = Set<FileIdentity>()
        var entryCount = 0

        func buildChildren(in dirURL: URL, relPrefix: String, depth: Int) -> [SkillFileNode] {
            guard depth < Self.maxTreeDepth, entryCount < Self.maxTreeEntries else {
                return []
            }
            if let fid = Self.fileIdentity(for: dirURL.path, followSymlinks: false) {
                guard visited.insert(fid).inserted else { return [] }
            }

            let fm = FileManager.default
            guard let urls = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.fileSizeKey],
                options: []
            ) else {
                return []
            }

            var nodes: [SkillFileNode] = []
            for url in urls {
                guard entryCount < Self.maxTreeEntries else { break }
                let name = url.lastPathComponent
                if name == ".DS_Store" || Self.ignoredTreeDirectories.contains(name) {
                    continue
                }
                entryCount += 1

                let relPath = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
                var st = stat()
                guard lstat(url.path, &st) == 0 else { continue }
                let mode = st.st_mode & S_IFMT

                if mode == S_IFLNK {
                    let strict = RootPathValidator.canonicalizeStrict(url)
                    let resolved = strict.url
                    let escapes = !strict.fullyResolved || (resolved.path != canonicalRoot.path && !resolved.path.hasPrefix(canonicalRootPrefix))
                    var targetSize = Int64(st.st_size)
                    var targetExec = false
                    if !escapes {
                        var tStat = stat()
                        if stat(url.path, &tStat) == 0, (tStat.st_mode & S_IFMT) == S_IFREG {
                            targetSize = Int64(tStat.st_size)
                            targetExec = Self.isExecutableFile(at: resolved, statInfo: tStat)
                        }
                    }
                    nodes.append(SkillFileNode(
                        name: name,
                        relativePath: relPath,
                        url: url,
                        isDirectory: false,
                        isSymlink: true,
                        isEscapingSymlink: escapes,
                        isExecutable: targetExec,
                        isSensitive: Self.isSensitiveFileName(name),
                        sizeBytes: targetSize,
                        children: nil
                    ))
                } else if mode == S_IFDIR {
                    let subChildren = buildChildren(in: url, relPrefix: relPath, depth: depth + 1)
                    nodes.append(SkillFileNode(
                        name: name,
                        relativePath: relPath,
                        url: url,
                        isDirectory: true,
                        isSymlink: false,
                        isEscapingSymlink: false,
                        isExecutable: false,
                        isSensitive: false,
                        sizeBytes: 0,
                        children: subChildren
                    ))
                } else if mode == S_IFREG {
                    let isExec = Self.isExecutableFile(at: url, statInfo: st)
                    nodes.append(SkillFileNode(
                        name: name,
                        relativePath: relPath,
                        url: url,
                        isDirectory: false,
                        isSymlink: false,
                        isEscapingSymlink: false,
                        isExecutable: isExec,
                        isSensitive: Self.isSensitiveFileName(name),
                        sizeBytes: Int64(st.st_size),
                        children: nil
                    ))
                }
            }

            return nodes.sorted { lhs, rhs in
                if relPrefix.isEmpty {
                    if lhs.name == "SKILL.md" && rhs.name != "SKILL.md" { return true }
                    if rhs.name == "SKILL.md" && lhs.name != "SKILL.md" { return false }
                }
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }

        let rootChildren = buildChildren(in: canonicalRoot, relPrefix: "", depth: 0)
        return SkillFileNode(
            name: canonicalRoot.lastPathComponent,
            relativePath: "",
            url: canonicalRoot,
            isDirectory: true,
            isSymlink: false,
            isEscapingSymlink: false,
            isExecutable: false,
            isSensitive: false,
            sizeBytes: 0,
            children: rootChildren
        )
    }

    // MARK: - Executable & Sensitive Detection (Red-Team F1/F12)

    public static func isExecutableFile(at url: URL, statInfo: stat? = nil) -> Bool {
        let ext = url.pathExtension.lowercased()
        if executableExtensions.contains(ext) {
            return true
        }

        var st = stat()
        if let provided = statInfo {
            st = provided
        } else if lstat(url.path, &st) != 0 {
            return false
        }

        if (st.st_mode & 0o111) != 0 {
            return true
        }

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count >= 2 else {
            return false
        }

        if header[0] == 0x23 && header[1] == 0x21 { // "#!"
            return true
        }
        if header.count == 4 {
            let magic = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            let machOMagics: Set<UInt32> = [
                0xFEEDFACE, 0xCEFAEDFE,
                0xFEEDFACF, 0xCFFAEDFE,
                0xCAFEBABE, 0xBEBAFECA
            ]
            if machOMagics.contains(magic) {
                return true
            }
        }
        return false
    }

    public static func isSensitiveFileName(_ fileName: String) -> Bool {
        let lower = fileName.lowercased()
        if lower == ".env" { return true }
        if lower.hasPrefix(".env.") && lower != ".env.example" && lower != ".env.sample" && lower != ".env.template" {
            return true
        }
        if lower.hasSuffix(".pem") || lower.hasSuffix(".key") || lower.hasSuffix(".p12") || lower.hasSuffix(".pfx") {
            return true
        }
        return false
    }

    // MARK: - Single-Pass Parallel Directory Inspector

    private struct DiscoveredSlot: Sendable {
        let skillName: SkillName
        let agentId: String
        let agentDisplayName: String
        let rootPath: URL
        let path: URL
        let resolvedPath: URL?
        let isLibraryRoot: Bool
        let isSymlink: Bool
        let isBrokenSymlink: Bool
        let symlinkRawDestination: String?
    }

    private struct InspectedDirectory: Sendable {
        let skillMDHash: String?
        let treeHash: String
        let fileHashes: [String: String]
        let diskBytes: Int64
        let sensitiveFiles: [String]
        let frontmatter: SkillFrontmatter?
        let modifiedAt: Date?
    }

    private func discoverSlots(
        in rootURL: URL,
        agentId: String,
        agentDisplayName: String,
        isLibraryRoot: Bool
    ) -> [DiscoveredSlot] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return []
        }

        var slots: [DiscoveredSlot] = []
        for item in items {
            let baseName = item.lastPathComponent

            if baseName == ".system" && !isLibraryRoot {
                var st = stat()
                if lstat(item.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR {
                    slots.append(contentsOf: discoverSlots(
                        in: item,
                        agentId: agentId,
                        agentDisplayName: agentDisplayName,
                        isLibraryRoot: false
                    ))
                }
                continue
            }

            if baseName.hasPrefix(".") { continue }
            guard let validatedName = try? SkillName(baseName) else { continue }

            var lst = stat()
            guard lstat(item.path, &lst) == 0 else { continue }
            let mode = lst.st_mode & S_IFMT
            if mode == S_IFREG { continue }

            var isSymlink = false
            var isBrokenSymlink = false
            var rawDestination: String?
            var resolvedURL: URL?

            if mode == S_IFLNK {
                isSymlink = true
                rawDestination = try? fm.destinationOfSymbolicLink(atPath: item.path)
                var targetStat = stat()
                if stat(item.path, &targetStat) == 0, (targetStat.st_mode & S_IFMT) == S_IFDIR {
                    resolvedURL = RootPathValidator.canonicalize(item)
                } else if stat(item.path, &targetStat) != 0 {
                    isBrokenSymlink = true
                } else {
                    continue
                }
            } else if mode == S_IFDIR {
                resolvedURL = RootPathValidator.canonicalize(item)
            } else {
                continue
            }

            slots.append(DiscoveredSlot(
                skillName: validatedName,
                agentId: agentId,
                agentDisplayName: agentDisplayName,
                rootPath: rootURL,
                path: item,
                resolvedPath: resolvedURL,
                isLibraryRoot: isLibraryRoot,
                isSymlink: isSymlink,
                isBrokenSymlink: isBrokenSymlink,
                symlinkRawDestination: rawDestination
            ))
        }
        return slots
    }

    private static func inspectDirectorySinglePass(
        at targetDir: URL,
        expectedDirectoryName: String,
        parser: FrontmatterParser
    ) -> InspectedDirectory? {
        let fm = FileManager.default
        let skillMDURL = targetDir.appendingPathComponent("SKILL.md", isDirectory: false)
        guard fm.fileExists(atPath: skillMDURL.path) else {
            return nil
        }

        var fileHashes: [String: String] = [:]
        var diskBytes: Int64 = 0
        var sensitiveFiles: [String] = []
        var visited = Set<FileIdentity>()
        var skillMDData: Data?
        var skillMDModDate: Date?
        var entryCount = 0

        func walk(dir: URL, relPrefix: String, depth: Int) {
            guard depth <= maxTreeDepth, entryCount < maxTreeEntries else { return }
            if let fid = fileIdentity(for: dir.path, followSymlinks: false) {
                guard visited.insert(fid).inserted else { return }
            }
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: []) else {
                return
            }
            for item in items {
                guard entryCount < maxTreeEntries else { break }
                let name = item.lastPathComponent
                if DriftAnalyzer.ignoredFileNames.contains(name) || DriftAnalyzer.ignoredDirectoryNames.contains(name) {
                    continue
                }
                entryCount += 1
                let rel = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
                var st = stat()
                guard lstat(item.path, &st) == 0 else { continue }
                let mode = st.st_mode & S_IFMT

                if mode == S_IFLNK {
                    let dest = (try? fm.destinationOfSymbolicLink(atPath: item.path)) ?? ""
                    fileHashes[rel] = "symlink:\(DriftAnalyzer.sha256Hex(Data(dest.utf8)))"
                } else if mode == S_IFDIR {
                    walk(dir: item, relPrefix: rel, depth: depth + 1)
                } else if mode == S_IFREG {
                    diskBytes += Int64(st.st_size)
                    if isSensitiveFileName(name) {
                        sensitiveFiles.append(rel)
                    }
                    if rel == "SKILL.md" {
                        if let data = try? Data(contentsOf: item) {
                            fileHashes[rel] = DriftAnalyzer.sha256Hex(data)
                            skillMDData = data
                            skillMDModDate = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
                        }
                    } else if let handle = try? FileHandle(forReadingFrom: item) {
                        defer { try? handle.close() }
                        var fileHasher = SHA256()
                        while let chunk = try? handle.read(upToCount: 65_536), !chunk.isEmpty {
                            fileHasher.update(data: chunk)
                        }
                        fileHashes[rel] = fileHasher.finalize().map { String(format: "%02x", $0) }.joined()
                    }
                }
            }
        }

        walk(dir: targetDir, relPrefix: "", depth: 0)

        var hasher = SHA256()
        for key in fileHashes.keys.sorted() {
            if let hash = fileHashes[key] {
                hasher.update(data: Data("\(key)=\(hash)\n".utf8))
            }
        }
        let treeHash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let skillMDHash = fileHashes["SKILL.md"]
        let frontmatter = skillMDData
            .flatMap { String(data: $0, encoding: .utf8) }
            .map { parser.parse($0, expectedDirectoryName: expectedDirectoryName) }

        return InspectedDirectory(
            skillMDHash: skillMDHash,
            treeHash: treeHash,
            fileHashes: fileHashes,
            diskBytes: diskBytes,
            sensitiveFiles: sensitiveFiles.sorted(),
            frontmatter: frontmatter,
            modifiedAt: skillMDModDate
        )
    }

    private struct FileIdentity: Hashable {
        let dev: dev_t
        let ino: ino_t
    }

    private static func fileIdentity(for path: String, followSymlinks: Bool) -> FileIdentity? {
        var st = stat()
        let rc = followSymlinks ? stat(path, &st) : lstat(path, &st)
        guard rc == 0 else { return nil }
        return FileIdentity(dev: st.st_dev, ino: st.st_ino)
    }
}
