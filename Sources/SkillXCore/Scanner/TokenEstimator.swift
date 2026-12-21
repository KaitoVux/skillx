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
}
