import Foundation

/// Per-agent startup metadata token breakdown separated into 4 ownership buckets (Red-Team F14),
/// including skills inherited from shared roots (e.g., Codex reading `~/.agents/skills`).
public struct AgentTokenBreakdown: Identifiable, Hashable, Sendable {
    public let id: String
    public let agentId: String
    public let agentDisplayName: String
    public let agentKitTokens: Int
    public let otherExternalTokens: Int
    public let skillXTokens: Int
    public let unmanagedTokens: Int
    public let activeCount: Int
    public let inheritedCount: Int
    public let duplicateMountCount: Int

    public var totalTokens: Int {
        agentKitTokens + otherExternalTokens + skillXTokens + unmanagedTokens
    }

    public init(
        agentId: String,
        agentDisplayName: String,
        agentKitTokens: Int,
        otherExternalTokens: Int,
        skillXTokens: Int,
        unmanagedTokens: Int,
        activeCount: Int,
        inheritedCount: Int = 0,
        duplicateMountCount: Int = 0
    ) {
        self.id = agentId
        self.agentId = agentId
        self.agentDisplayName = agentDisplayName
        self.agentKitTokens = agentKitTokens
        self.otherExternalTokens = otherExternalTokens
        self.skillXTokens = skillXTokens
        self.unmanagedTokens = unmanagedTokens
        self.activeCount = activeCount
        self.inheritedCount = inheritedCount
        self.duplicateMountCount = duplicateMountCount
    }
}

/// Estimates startup system-prompt metadata tokens per skill & per agent.
public struct TokenEstimator: Sendable {
    /// Fixed YAML/prompt framing overhead per listed skill entry (`- name (path): description`).
    public static let promptFramingTokens = 14
    /// Soft recommended metadata token budget per agent.
    public static let softBudgetLimit = 15_000

    public init() {}

    /// Estimates startup metadata tokens for a single skill (`ceil(chars / 4.0)` + framing overhead).
    public func estimateSkillTokens(name: String, description: String) -> Int {
        let chars = name.count + description.count
        let textTokens = Int(ceil(Double(chars) / 4.0))
        return textTokens + Self.promptFramingTokens
    }

    /// Computes 4-bucket per-agent metadata token breakdowns across all enabled targets,
    /// deduplicating skills inherited from `target.inheritedRootIds` (e.g. Codex + `~/.agents/skills`).
    public func estimatePerAgent(
        skills: [SkillRecord],
        targets: [AgentTarget]
    ) -> [AgentTokenBreakdown] {
        let enabledTargetIds = Set(targets.filter(\.isEnabled).map(\.id))

        return targets.filter(\.isEnabled).map { target in
            var akTokens = 0
            var otherExternalTokens = 0
            var sxTokens = 0
            var unmanagedTokens = 0
            var activeCount = 0
            var inheritedCount = 0
            var duplicateCount = 0

            let activeInheritedIds = target.inheritedRootIds.filter { enabledTargetIds.contains($0) }

            for skill in skills {
                let directInstance = skill.instances.first(where: {
                    $0.agentId == target.id && $0.mountState.isMounted && !$0.mountState.isBroken
                })
                let inheritedInstance = activeInheritedIds.isEmpty ? nil : skill.instances.first(where: {
                    activeInheritedIds.contains($0.agentId) && $0.mountState.isMounted && !$0.mountState.isBroken
                })

                guard let effectiveInstance = directInstance ?? inheritedInstance else {
                    continue
                }

                activeCount += 1
                if directInstance == nil && inheritedInstance != nil {
                    inheritedCount += 1
                } else if directInstance != nil && inheritedInstance != nil {
                    duplicateCount += 1
                }

                let tokens = skill.estimatedMetadataTokens
                switch effectiveInstance.ownership {
                case .externalAgentKit:
                    akTokens += tokens
                case .externalSkillsCLI, .externalPlugin, .externalBuiltin, .externalDependentSymlink:
                    otherExternalTokens += tokens
                case .skillXLibrary:
                    sxTokens += tokens
                case .unmanagedLocal:
                    unmanagedTokens += tokens
                }
            }

            return AgentTokenBreakdown(
                agentId: target.id,
                agentDisplayName: target.displayName,
                agentKitTokens: akTokens,
                otherExternalTokens: otherExternalTokens,
                skillXTokens: sxTokens,
                unmanagedTokens: unmanagedTokens,
                activeCount: activeCount,
                inheritedCount: inheritedCount,
                duplicateMountCount: duplicateCount
            )
        }
    }

    // MARK: - Effective Total (Global + Project) Per-Agent Budget (Red-Team A1)

    /// Maps a project-scope `ProjectAgentTarget.id` to corresponding global `AgentTarget.id`(s)
    /// so Effective Total deduplicates across global + project runtimes accurately.
    public static func globalTargetIds(forProjectAgentId projectAgentId: String) -> [String] {
        switch projectAgentId {
        case "gemini":
            return ["antigravity-cli", "gemini-config"]
        default:
            return [projectAgentId]
        }
    }

    /// Computes Effective Total (`Global + Project`) startup metadata tokens per enabled project agent.
    /// Deduplicates skills shadowed by the project (per-agent!) and inherited `.agents/skills` mounts.
    public func estimateEffectiveProjectTotal(
        globalSkills: [SkillRecord],
        projectSkills: [SkillRecord],
        globalTargets: [AgentTarget],
        projectTargets: [ProjectAgentTarget]
    ) -> [EffectiveAgentTokenBreakdown] {
        let enabledGlobalTargets = globalTargets.filter(\.isEnabled)
        let enabledGlobalById = Dictionary(uniqueKeysWithValues: enabledGlobalTargets.map { ($0.id, $0) })
        let enabledProjectIds = Set(projectTargets.filter(\.isEnabled).map(\.id))

        return projectTargets.filter(\.isEnabled).map { projTarget in
            // 1. Collect effective project skills for this agent (direct + project inherited)
            let activeProjInherited = projTarget.inheritedRootIds.filter { enabledProjectIds.contains($0) }
            var projectByName: [SkillName: (tokens: Int, ownership: OwnershipTier, isInheritedOnly: Bool)] = [:]

            for skill in projectSkills where !skill.isAvailableFromLibraryOnly {
                let direct = skill.agentInstances.first {
                    $0.agentId == projTarget.id && $0.mountState.isMounted && !$0.mountState.isBroken
                }
                let inherited = activeProjInherited.isEmpty ? nil : skill.agentInstances.first {
                    activeProjInherited.contains($0.agentId) && $0.mountState.isMounted && !$0.mountState.isBroken
                }
                guard let eff = direct ?? inherited else { continue }
                projectByName[skill.name] = (
                    tokens: skill.estimatedMetadataTokens,
                    ownership: eff.ownership,
                    isInheritedOnly: (direct == nil && inherited != nil)
                )
            }

            // 2. Collect effective global skills for the mapped global runtime(s), deduplicated by SkillName
            let mappedGlobalIds = Self.globalTargetIds(forProjectAgentId: projTarget.id)
            var globalEffectiveRootIds = Set<String>()
            for gid in mappedGlobalIds {
                guard let gt = enabledGlobalById[gid] else { continue }
                globalEffectiveRootIds.insert(gt.id)
                for inh in gt.inheritedRootIds where enabledGlobalById[inh] != nil {
                    globalEffectiveRootIds.insert(inh)
                }
            }

            var globalByName: [SkillName: (tokens: Int, ownership: OwnershipTier)] = [:]
            if !globalEffectiveRootIds.isEmpty {
                for skill in globalSkills {
                    if let inst = skill.agentInstances.first(where: {
                        globalEffectiveRootIds.contains($0.agentId) && $0.mountState.isMounted && !$0.mountState.isBroken
                    }) {
                        globalByName[skill.name] = (tokens: skill.estimatedMetadataTokens, ownership: inst.ownership)
                    }
                }
            }

            // 3. Merge: project skill shadows global skill of same SkillName for THIS agent
            var globalTokens = 0
            var projectTokens = 0
            var akTokens = 0
            var otherExtTokens = 0
            var sxTokens = 0
            var unmTokens = 0
            var globalActiveCount = 0
            var projectActiveCount = 0
            var shadowedGlobalCount = 0
            var inheritedCount = 0

            func addToBucket(_ tokens: Int, ownership: OwnershipTier) {
                switch ownership {
                case .externalAgentKit: akTokens += tokens
                case .externalSkillsCLI, .externalPlugin, .externalBuiltin, .externalDependentSymlink:
                    otherExtTokens += tokens
                case .skillXLibrary: sxTokens += tokens
                case .unmanagedLocal: unmTokens += tokens
                }
            }

            for (name, projEntry) in projectByName {
                projectActiveCount += 1
                projectTokens += projEntry.tokens
                if projEntry.isInheritedOnly { inheritedCount += 1 }
                if globalByName[name] != nil {
                    shadowedGlobalCount += 1
                }
                addToBucket(projEntry.tokens, ownership: projEntry.ownership)
            }

            for (name, globEntry) in globalByName where projectByName[name] == nil {
                globalActiveCount += 1
                globalTokens += globEntry.tokens
                addToBucket(globEntry.tokens, ownership: globEntry.ownership)
            }

            return EffectiveAgentTokenBreakdown(
                agentId: projTarget.id,
                agentDisplayName: projTarget.displayName,
                globalTokens: globalTokens,
                projectTokens: projectTokens,
                agentKitTokens: akTokens,
                otherExternalTokens: otherExtTokens,
                skillXTokens: sxTokens,
                unmanagedTokens: unmTokens,
                globalActiveCount: globalActiveCount,
                projectActiveCount: projectActiveCount,
                shadowedGlobalCount: shadowedGlobalCount,
                inheritedCount: inheritedCount
            )
        }
    }
}

/// Effective Total (`Global + Project`) startup metadata token breakdown for a project agent runtime.
public struct EffectiveAgentTokenBreakdown: Identifiable, Hashable, Sendable {
    public let id: String
    public let agentId: String
    public let agentDisplayName: String
    public let globalTokens: Int
    public let projectTokens: Int
    public let agentKitTokens: Int
    public let otherExternalTokens: Int
    public let skillXTokens: Int
    public let unmanagedTokens: Int
    public let globalActiveCount: Int
    public let projectActiveCount: Int
    public let shadowedGlobalCount: Int
    public let inheritedCount: Int

    public var totalTokens: Int { globalTokens + projectTokens }
    public var totalActiveCount: Int { globalActiveCount + projectActiveCount }

    public init(
        agentId: String,
        agentDisplayName: String,
        globalTokens: Int,
        projectTokens: Int,
        agentKitTokens: Int,
        otherExternalTokens: Int,
        skillXTokens: Int,
        unmanagedTokens: Int,
        globalActiveCount: Int,
        projectActiveCount: Int,
        shadowedGlobalCount: Int,
        inheritedCount: Int
    ) {
        self.id = agentId
        self.agentId = agentId
        self.agentDisplayName = agentDisplayName
        self.globalTokens = globalTokens
        self.projectTokens = projectTokens
        self.agentKitTokens = agentKitTokens
        self.otherExternalTokens = otherExternalTokens
        self.skillXTokens = skillXTokens
        self.unmanagedTokens = unmanagedTokens
        self.globalActiveCount = globalActiveCount
        self.projectActiveCount = projectActiveCount
        self.shadowedGlobalCount = shadowedGlobalCount
        self.inheritedCount = inheritedCount
    }
}
