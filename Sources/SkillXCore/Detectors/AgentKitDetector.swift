import Foundation
import Darwin

/// Detects AgentKit (`ak`) managed skills from `~/.agentkit/state/skill-lock.json`
/// and deduplicated `~/.agentkit/state/skill-projections/*.json` receipts.
/// Fails CLOSED on unreadable/corrupt lockfiles (Red-Team F2/F9).
public struct AgentKitDetector: OwnershipDetector, Sendable {
    public let id = "agentkit"
    public let lockfileErrors: [LockfileError]

    private let packagesByAlias: [String: PackageInfo]
    private let receiptsByCanonicalRoot: [String: [String: ReceiptEntry]]
    private let skillLockPath: URL
    private let skillLockUnreadable: Bool
    private let agentKitInstalled: Bool

    private struct PackageInfo: Sendable {
        let identity: String
        let kit: String?
    }

    private struct ReceiptEntry: Sendable {
        let identity: String
        let kit: String?
    }

    // MARK: - JSON Schemas matching real ~/.agentkit/state/*

    private struct SkillLockFile: Decodable {
        struct Package: Decodable {
            struct Source: Decodable {
                let kit: String?
                let owner: String?
            }
            let aliases: [String]?
            let identity: String
            let sources: [Source]?
        }
        let packages: [Package]?
    }

    private struct ProjectionReceiptFile: Decodable {
        struct Target: Decodable {
            let root: String
            let resolvedRoot: String?
            let rootIdentity: String?
        }
        struct Projection: Decodable {
            struct Owner: Decodable {
                let owner: String?
                let identity: String?
            }
            let alias: String
            let owners: [Owner]?
        }
        let schema: String?
        let target: Target
        let projections: [Projection]
    }

    public init(paths: SkillXPaths) {
        self.skillLockPath = paths.agentKitSkillLockFile
        let fm = FileManager.default
        var errors: [LockfileError] = []
        var pkgMap: [String: PackageInfo] = [:]
        var lockUnreadable = false

        // 1. Parse ~/.agentkit/state/skill-lock.json if present
        if fm.fileExists(atPath: paths.agentKitSkillLockFile.path) {
            do {
                let data = try Data(contentsOf: paths.agentKitSkillLockFile)
                let decoded = try JSONDecoder().decode(SkillLockFile.self, from: data)
                for pkg in decoded.packages ?? [] {
                    let kit = pkg.sources?.first?.kit ?? pkg.sources?.first?.owner
                    let info = PackageInfo(identity: pkg.identity, kit: kit)
                    for alias in pkg.aliases ?? [] {
                        pkgMap[alias] = info
                    }
                }
            } catch {
                lockUnreadable = true
                errors.append(LockfileError(
                    path: paths.agentKitSkillLockFile,
                    message: "Failed to parse AgentKit skill-lock.json: \(error.localizedDescription)"
                ))
            }
        }

        // 2. Parse and deduplicate ~/.agentkit/state/skill-projections/*.json if present
        struct CandidateReceipt {
            let url: URL
            let rootCanonical: String
            let rootIdentity: String?
            let mtime: Date
            let entries: [String: ReceiptEntry]
        }

        var candidatesByRoot: [String: [CandidateReceipt]] = [:]
        if fm.fileExists(atPath: paths.agentKitProjectionsDirectory.path) {
            do {
                let items = try fm.contentsOfDirectory(
                    at: paths.agentKitProjectionsDirectory,
                    includingPropertiesForKeys: [.contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                )
                for item in items where item.pathExtension.lowercased() == "json" {
                    do {
                        let data = try Data(contentsOf: item)
                        let receipt = try JSONDecoder().decode(ProjectionReceiptFile.self, from: data)
                        let rawRoot = receipt.target.resolvedRoot ?? receipt.target.root
                        let canonicalRoot = RootPathValidator.expandPath(rawRoot, homeDirectory: paths.homeDirectory).path
                        let mtime = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast

                        var map: [String: ReceiptEntry] = [:]
                        for proj in receipt.projections {
                            let owner = proj.owners?.first
                            let identity = owner?.identity ?? pkgMap[proj.alias]?.identity ?? "@agentkit/\(proj.alias)"
                            let kit = owner?.owner ?? pkgMap[proj.alias]?.kit
                            map[proj.alias] = ReceiptEntry(identity: identity, kit: kit)
                        }

                        candidatesByRoot[canonicalRoot, default: []].append(
                            CandidateReceipt(
                                url: item,
                                rootCanonical: canonicalRoot,
                                rootIdentity: receipt.target.rootIdentity,
                                mtime: mtime,
                                entries: map
                            )
                        )
                    } catch {
                        errors.append(LockfileError(
                            path: item,
                            message: "Failed to parse AgentKit projection receipt \(item.lastPathComponent): \(error.localizedDescription)"
                        ))
                    }
                }
            } catch {
                errors.append(LockfileError(
                    path: paths.agentKitProjectionsDirectory,
                    message: "Failed to list AgentKit skill-projections directory: \(error.localizedDescription)"
                ))
            }
        }

        // Deduplicate multiple receipts for the same target root:
        // prefer matching live directory (fsid, ino), else latest mtime (Red-Team F9).
        var selectedReceipts: [String: [String: ReceiptEntry]] = [:]
        for (rootCanonical, candidates) in candidatesByRoot {
            let liveIdentity = Self.posixRootIdentity(forPath: rootCanonical)
            let sorted = candidates.sorted { lhs, rhs in
                let lhsMatchesLive = (liveIdentity != nil && lhs.rootIdentity == liveIdentity)
                let rhsMatchesLive = (liveIdentity != nil && rhs.rootIdentity == liveIdentity)
                if lhsMatchesLive != rhsMatchesLive {
                    return lhsMatchesLive
                }
                return lhs.mtime > rhs.mtime
            }
            if let winner = sorted.first {
                selectedReceipts[rootCanonical] = winner.entries
            }
        }

        self.packagesByAlias = pkgMap
        self.receiptsByCanonicalRoot = selectedReceipts
        self.lockfileErrors = errors
        self.skillLockUnreadable = lockUnreadable
        self.agentKitInstalled = fm.fileExists(atPath: paths.agentKitStateDirectory.path)
    }

    public func classify(_ context: OwnershipContext) -> DetectionResult {
        let alias = context.skillName.rawValue
        let canonicalRoot = RootPathValidator.canonicalize(context.rootPath).path

        // 1. Exact receipt match for this root
        if let rootEntries = receiptsByCanonicalRoot[canonicalRoot],
           let entry = rootEntries[alias] {
            return .matched(.externalAgentKit(identity: entry.identity, kit: entry.kit))
        }

        // 2. Global skill-lock.json alias match (essential for Gemini roots that lack receipts — Red-Team F9)
        if let pkg = packagesByAlias[alias] {
            return .matched(.externalAgentKit(identity: pkg.identity, kit: pkg.kit))
        }

        // 3. Reserved `ak-*` namespace guard whenever AgentKit is installed on host
        //    (covers core `ak-*` skills like `ak-agentkit` even across `ak` auto-update lockfile churn)
        if agentKitInstalled && alias.hasPrefix("ak-") {
            return .matched(.externalAgentKit(identity: "@agentkit/\(alias)", kit: nil))
        }

        // 4. Fail-closed fallback if skill-lock.json is unreadable
        if skillLockUnreadable {
            if alias.hasPrefix("ak-") {
                return .matched(.externalAgentKit(identity: "@agentkit/\(alias)", kit: nil))
            }
            return .unreadableLockfile(skillLockPath, "AgentKit skill-lock.json is unreadable.")
        }

        return .unmatched
    }

    /// Computes AgentKit's `posix:fsid-<hex>:<ino>` identifier for matching active receipts.
    private static func posixRootIdentity(forPath path: String) -> String? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        var stfs = statfs()
        guard statfs(path, &stfs) == 0 else { return nil }
        let fsid0 = UInt32(bitPattern: stfs.f_fsid.val.0)
        let fsid1 = UInt32(bitPattern: stfs.f_fsid.val.1)
        let fsidHex = String(format: "%08x%08x", fsid0, fsid1)
        return "posix:fsid-\(fsidHex):\(st.st_ino)"
    }
}
