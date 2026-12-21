import Foundation
import CryptoKit
import Darwin

// MARK: - Side-by-Side Diff Types

public enum DiffRowKind: String, Hashable, Sendable {
    case unchanged
    case added
    case removed
    case modified
}

public struct SideBySideDiffRow: Identifiable, Hashable, Sendable {
    public let id: Int
    public let leftLineNumber: Int?
    public let leftText: String?
    public let rightLineNumber: Int?
    public let rightText: String?
    public let kind: DiffRowKind

    public init(
        id: Int,
        leftLineNumber: Int?,
        leftText: String?,
        rightLineNumber: Int?,
        rightText: String?,
        kind: DiffRowKind
    ) {
        self.id = id
        self.leftLineNumber = leftLineNumber
        self.leftText = leftText
        self.rightLineNumber = rightLineNumber
        self.rightText = rightText
        self.kind = kind
    }
}

public struct DriftSummary: Hashable, Sendable {
    public let isDrifted: Bool
    public let differingSiblingFiles: [String]

    public init(isDrifted: Bool, differingSiblingFiles: [String]) {
        self.isDrifted = isDrifted
        self.differingSiblingFiles = differingSiblingFiles
    }
}

// MARK: - DriftAnalyzer (Red-Team F8)

/// Computes CryptoKit SHA-256 digests for both `SKILL.md` AND the full skill directory tree,
/// detects sibling file drift across instances, and builds side-by-side line diffs.
public struct DriftAnalyzer: Sendable {
    public static let ignoredDirectoryNames: Set<String> = [
        ".git",
        "__pycache__",
        "node_modules",
        ".venv",
        ".DS_Store"
    ]

    public static let ignoredFileNames: Set<String> = [
        ".DS_Store"
    ]

    public init() {}

    /// Computes lowercase hex SHA-256 of raw data.
    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Computes SHA-256 of a file using streaming 64 KB chunks so large assets never spike RAM.
    public func sha256ForFile(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            guard let chunk = try? handle.read(upToCount: 65_536), !chunk.isEmpty else {
                break
            }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Walks a skill directory without following escaping symlinks and returns a map
    /// of relative path -> SHA-256 hex digest, plus a deterministic combined tree digest.
    public func computeDirectoryManifest(at rootURL: URL) -> (treeHash: String?, fileHashes: [String: String]) {
        let fm = FileManager.default
        let canonicalRoot = RootPathValidator.canonicalize(rootURL)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: canonicalRoot.path, isDirectory: &isDir), isDir.boolValue else {
            return (nil, [:])
        }

        var fileHashes: [String: String] = [:]
        var visitedDirs = Set<FileIdentity>()
        var entryCount = 0

        func walk(dir: URL, relPrefix: String, depth: Int) {
            guard depth <= DirectoryScanner.maxTreeDepth, entryCount < DirectoryScanner.maxTreeEntries else { return }
            if let fid = Self.fileIdentity(for: dir.path) {
                guard visitedDirs.insert(fid).inserted else { return }
            }
            guard let children = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: []
            ) else { return }

            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard entryCount < DirectoryScanner.maxTreeEntries else { break }
                let name = child.lastPathComponent
                if Self.ignoredFileNames.contains(name) || Self.ignoredDirectoryNames.contains(name) {
                    continue
                }
                entryCount += 1
                let relPath = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"

                // Use lstat to avoid following symlinks blindly (cycle & escape protection)
                var st = stat()
                guard lstat(child.path, &st) == 0 else { continue }
                let mode = st.st_mode & S_IFMT

                if mode == S_IFLNK {
                    let dest = (try? fm.destinationOfSymbolicLink(atPath: child.path)) ?? ""
                    fileHashes[relPath] = "symlink:\(Self.sha256Hex(Data(dest.utf8)))"
                } else if mode == S_IFDIR {
                    walk(dir: child, relPrefix: relPath, depth: depth + 1)
                } else if mode == S_IFREG {
                    if let digest = sha256ForFile(at: child) {
                        fileHashes[relPath] = digest
                    }
                }
            }
        }

        walk(dir: canonicalRoot, relPrefix: "", depth: 0)

        var hasher = SHA256()
        for key in fileHashes.keys.sorted() {
            if let hash = fileHashes[key] {
                hasher.update(data: Data("\(key)=\(hash)\n".utf8))
            }
        }
        let combined = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (combined, fileHashes)
    }

    /// Analyzes drift across all mounted non-broken instances of a skill.
    /// Flags `isDrifted` whenever >1 distinct canonical instance differs in `skillMDHash` OR `treeHash`.
    public func analyzeDrift(
        instances: [SkillInstance],
        precomputedManifests: [String: [String: String]] = [:]
    ) -> DriftSummary {
        let valid = instances.filter { !$0.mountState.isBroken && $0.mountState.isMounted }
        guard valid.count > 1 else {
            return DriftSummary(isDrifted: false, differingSiblingFiles: [])
        }

        // Deduplicate by resolved canonical path so two symlinks to the same target are never drifted.
        var uniqueByCanonical: [String: SkillInstance] = [:]
        for inst in valid {
            let key = RootPathValidator.canonicalize(inst.resolvedPath ?? inst.path).path
            if uniqueByCanonical[key] == nil {
                uniqueByCanonical[key] = inst
            }
        }
        let distinctInstances = Array(uniqueByCanonical.values)
        guard distinctInstances.count > 1 else {
            return DriftSummary(isDrifted: false, differingSiblingFiles: [])
        }

        let skillHashes = Set(distinctInstances.compactMap(\.skillMDHash))
        let treeHashes = Set(distinctInstances.compactMap(\.treeHash))
        let isDrifted = skillHashes.count > 1 || treeHashes.count > 1

        guard isDrifted else {
            return DriftSummary(isDrifted: false, differingSiblingFiles: [])
        }

        // Compute exact differing relative paths across instances (reusing precomputed manifests when available)
        let manifests = distinctInstances.map { inst -> [String: String] in
            let url = inst.resolvedPath ?? inst.path
            let canonicalKey = RootPathValidator.canonicalize(url).path
            if let cached = precomputedManifests[canonicalKey] {
                return cached
            }
            return computeDirectoryManifest(at: url).fileHashes
        }
        let allRelativePaths = Set(manifests.flatMap(\.keys))
        var differing: [String] = []
        for relPath in allRelativePaths.sorted() {
            let values = Set(manifests.map { $0[relPath] ?? "<missing>" })
            if values.count > 1 {
                differing.append(relPath)
            }
        }
        return DriftSummary(isDrifted: true, differingSiblingFiles: differing)
    }

    /// Computes side-by-side diff rows for two text strings using LCS alignment.
    public func computeSideBySideDiff(left: String, right: String) -> [SideBySideDiffRow] {
        let leftLines = left.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let rightLines = right.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")

        // Guard against huge files slowing down O(N*M) LCS: fall back to line-index pairing above 1500 lines.
        if leftLines.count * rightLines.count > 1_500_000 {
            return fallbackZipDiff(leftLines: leftLines, rightLines: rightLines)
        }

        let n = leftLines.count
        let m = rightLines.count
        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)

        if n > 0 && m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    if leftLines[i] == rightLines[j] {
                        dp[i][j] = dp[i + 1][j + 1] + 1
                    } else {
                        dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                    }
                }
            }
        }

        enum Op {
            case equal(Int, Int)
            case delete(Int)
            case insert(Int)
        }

        var ops: [Op] = []
        var i = 0
        var j = 0
        while i < n || j < m {
            if i < n && j < m && leftLines[i] == rightLines[j] {
                ops.append(.equal(i, j))
                i += 1
                j += 1
            } else if i < n && (j == m || dp[i + 1][j] >= dp[i][j + 1]) {
                ops.append(.delete(i))
                i += 1
            } else {
                ops.append(.insert(j))
                j += 1
            }
        }

        // Pair adjacent delete+insert runs into side-by-side modified rows
        var rows: [SideBySideDiffRow] = []
        var idx = 0
        var rowID = 0
        while idx < ops.count {
            switch ops[idx] {
            case .equal(let li, let ri):
                rows.append(SideBySideDiffRow(
                    id: rowID,
                    leftLineNumber: li + 1,
                    leftText: leftLines[li],
                    rightLineNumber: ri + 1,
                    rightText: rightLines[ri],
                    kind: .unchanged
                ))
                rowID += 1
                idx += 1
            case .delete, .insert:
                var deletes: [Int] = []
                var inserts: [Int] = []
                while idx < ops.count {
                    if case .delete(let li) = ops[idx] {
                        deletes.append(li)
                        idx += 1
                    } else if case .insert(let ri) = ops[idx] {
                        inserts.append(ri)
                        idx += 1
                    } else {
                        break
                    }
                }
                let pairCount = max(deletes.count, inserts.count)
                for p in 0..<pairCount {
                    let li = p < deletes.count ? deletes[p] : nil
                    let ri = p < inserts.count ? inserts[p] : nil
                    let kind: DiffRowKind
                    if li != nil && ri != nil {
                        kind = .modified
                    } else if li != nil {
                        kind = .removed
                    } else {
                        kind = .added
                    }
                    rows.append(SideBySideDiffRow(
                        id: rowID,
                        leftLineNumber: li.map { $0 + 1 },
                        leftText: li.map { leftLines[$0] },
                        rightLineNumber: ri.map { $0 + 1 },
                        rightText: ri.map { rightLines[$0] },
                        kind: kind
                    ))
                    rowID += 1
                }
            }
        }

        return rows
    }

    private func fallbackZipDiff(leftLines: [String], rightLines: [String]) -> [SideBySideDiffRow] {
        let count = max(leftLines.count, rightLines.count)
        return (0..<count).map { idx in
            let l = idx < leftLines.count ? leftLines[idx] : nil
            let r = idx < rightLines.count ? rightLines[idx] : nil
            let kind: DiffRowKind
            if l == r { kind = .unchanged }
            else if l != nil && r != nil { kind = .modified }
            else if l != nil { kind = .removed }
            else { kind = .added }
            return SideBySideDiffRow(
                id: idx,
                leftLineNumber: l != nil ? idx + 1 : nil,
                leftText: l,
                rightLineNumber: r != nil ? idx + 1 : nil,
                rightText: r,
                kind: kind
            )
        }
    }

    private struct FileIdentity: Hashable {
        let dev: dev_t
        let ino: ino_t
    }

    private static func fileIdentity(for path: String) -> FileIdentity? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileIdentity(dev: st.st_dev, ino: st.st_ino)
    }
}
