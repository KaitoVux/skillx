import Foundation

/// Parses and validates `agentskills.io` `SKILL.md` YAML frontmatter and provides
/// lossless surgical `version` patching (Red-Team F4).
public struct FrontmatterParser: Sendable {
    public enum PatchError: Error, LocalizedError, Equatable, Sendable {
        case missingFrontmatter
        case invalidVersion(String)
        case verificationFailed

        public var errorDescription: String? {
            switch self {
            case .missingFrontmatter:
                return "SKILL.md does not start with a valid YAML frontmatter block."
            case .invalidVersion(let v):
                return "Version '\(v)' contains disallowed characters or newlines."
            case .verificationFailed:
                return "Updated SKILL.md failed frontmatter re-validation."
            }
        }
    }

    public init() {}

    /// Parses `SKILL.md` content into `SkillFrontmatter`.
    public func parse(_ content: String, expectedDirectoryName: String? = nil) -> SkillFrontmatter {
        var findings: [SkillHealthFinding] = []

        guard let split = extractFrontmatterBlock(from: content) else {
            findings.append(SkillHealthFinding(
                severity: .error,
                code: "frontmatter.missing",
                message: "Missing YAML frontmatter delimited by '---'."
            ))
            return SkillFrontmatter(
                name: nil,
                description: nil,
                license: nil,
                compatibility: nil,
                version: nil,
                metadata: [:],
                rawYAML: "",
                body: content,
                isValidSpec: false,
                validationFindings: findings
            )
        }

        let parsed = parseYAMLKeyValues(split.rawYAML)
        let name = parsed.topLevel["name"]
        let description = parsed.topLevel["description"]
        let license = parsed.topLevel["license"]
        let compatibility = parsed.topLevel["compatibility"]
        let version = parsed.metadata["version"] ?? parsed.topLevel["version"]

        // Validate `name` per agentskills.io spec: ^[a-z0-9]+(-[a-z0-9]+)*$, <= 64 chars
        if let name, !name.isEmpty {
            if name.count > 64 {
                findings.append(SkillHealthFinding(
                    severity: .error,
                    code: "frontmatter.name.too_long",
                    message: "Frontmatter 'name' exceeds 64 characters (\(name.count))."
                ))
            }
            if !Self.isValidSpecName(name) {
                findings.append(SkillHealthFinding(
                    severity: .warning,
                    code: "frontmatter.name.format",
                    message: "Frontmatter 'name' ('\(name)') should use lowercase alphanumeric kebab-case."
                ))
            }
            if let expectedDirectoryName, expectedDirectoryName != name {
                findings.append(SkillHealthFinding(
                    severity: .warning,
                    code: "frontmatter.name.mismatch",
                    message: "Frontmatter 'name' ('\(name)') differs from folder name ('\(expectedDirectoryName)')."
                ))
            }
        } else {
            findings.append(SkillHealthFinding(
                severity: .error,
                code: "frontmatter.name.missing",
                message: "Missing required frontmatter field 'name'."
            ))
        }

        // Validate `description` per agentskills.io spec: required, <= 1024 chars
        if let description, !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if description.count > 1024 {
                findings.append(SkillHealthFinding(
                    severity: .warning,
                    code: "frontmatter.description.too_long",
                    message: "Frontmatter 'description' is \(description.count) chars (spec recommends <= 1024)."
                ))
            }
        } else {
            findings.append(SkillHealthFinding(
                severity: .error,
                code: "frontmatter.description.missing",
                message: "Missing required frontmatter field 'description'."
            ))
        }

        let isValid = !findings.contains { $0.severity == .error }
        return SkillFrontmatter(
            name: name,
            description: description,
            license: license,
            compatibility: compatibility,
            version: version,
            metadata: parsed.metadata,
            rawYAML: split.rawYAML,
            body: split.body,
            isValidSpec: isValid,
            validationFindings: findings
        )
    }

    /// Surgically updates `metadata.version` (if `metadata:` exists) or top-level `version`
    /// while preserving comments, unknown keys, CRLF/LF endings, block scalars, and body byte-for-byte.
    public func updateVersion(in content: String, newVersion: String) throws -> String {
        let trimmed = newVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\n"),
              !trimmed.contains("\r"),
              !trimmed.contains("\""),
              trimmed.count <= 64 else {
            throw PatchError.invalidVersion(newVersion)
        }

        guard let split = extractFrontmatterBlock(from: content) else {
            throw PatchError.missingFrontmatter
        }

        let newline = split.newline
        var yamlLines = split.rawYAML.isEmpty ? [] : split.rawYAML.components(separatedBy: newline)

        // Locate existing `metadata:` section if any
        if let metaIndex = yamlLines.firstIndex(where: { line in
            let s = line.trimmingCharacters(in: .whitespaces)
            return !line.hasPrefix(" ") && !line.hasPrefix("\t") && (s == "metadata:" || s.hasPrefix("metadata:#") || s.hasPrefix("metadata: #"))
        }) {
            var endOfMeta = metaIndex + 1
            var indent = "  "
            var existingVersionIdx: Int?

            while endOfMeta < yamlLines.count {
                let line = yamlLines[endOfMeta]
                let trimmedLine = line.trimmingCharacters(in: .whitespaces)
                if trimmedLine.isEmpty || trimmedLine.hasPrefix("#") {
                    endOfMeta += 1
                    continue
                }
                if line.hasPrefix(" ") || line.hasPrefix("\t") {
                    let leadingSpaces = String(line.prefix(while: { $0 == " " || $0 == "\t" }))
                    if indent == "  " { indent = leadingSpaces }
                    if trimmedLine.hasPrefix("version:") {
                        existingVersionIdx = endOfMeta
                        indent = leadingSpaces
                    }
                    endOfMeta += 1
                } else {
                    break
                }
            }

            let newLine = "\(indent)version: \"\(trimmed)\""
            if let existingVersionIdx {
                yamlLines[existingVersionIdx] = newLine
            } else {
                yamlLines.insert(newLine, at: metaIndex + 1)
            }
        } else if let topVersionIdx = yamlLines.firstIndex(where: { line in
            !line.hasPrefix(" ") && !line.hasPrefix("\t") && line.trimmingCharacters(in: .whitespaces).hasPrefix("version:")
        }) {
            yamlLines[topVersionIdx] = "version: \"\(trimmed)\""
        } else {
            yamlLines.append("version: \"\(trimmed)\"")
        }

        let updatedYAML = yamlLines.joined(separator: newline)
        let reconstructed = "\(split.openDelimiter)\(newline)\(updatedYAML)\(newline)\(split.closeDelimiter)\(split.afterClose)"

        // Re-validate parse before returning
        let reparsed = parse(reconstructed)
        guard reparsed.version == trimmed else {
            throw PatchError.verificationFailed
        }
        return reconstructed
    }

    // MARK: - Internal Extraction & YAML Parsing

    private struct FrontmatterSplit {
        let openDelimiter: String
        let rawYAML: String
        let closeDelimiter: String
        let afterClose: String
        let body: String
        let newline: String
    }

    private func extractFrontmatterBlock(from content: String) -> FrontmatterSplit? {
        let newline = content.contains("\r\n") ? "\r\n" : "\n"
        var working = content
        let hasBOM = working.hasPrefix("\u{FEFF}")
        if hasBOM {
            working.removeFirst()
        }

        let lines = working.components(separatedBy: newline)
        guard let firstLine = lines.first,
              firstLine.trimmingCharacters(in: .whitespaces) == "---" else {
            return nil
        }

        var closingIndex: Int?
        for idx in 1..<lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." {
                closingIndex = idx
                break
            }
        }

        guard let endIdx = closingIndex else {
            return nil
        }

        let yamlSlice = lines[1..<endIdx]
        let rawYAML = yamlSlice.joined(separator: newline)
        let remainingLines = lines[(endIdx + 1)...]
        let afterClose = remainingLines.isEmpty ? "" : newline + remainingLines.joined(separator: newline)
        let body = remainingLines.joined(separator: newline).trimmingCharacters(in: .whitespacesAndNewlines)

        let openDelim = (hasBOM ? "\u{FEFF}" : "") + firstLine
        return FrontmatterSplit(
            openDelimiter: openDelim,
            rawYAML: rawYAML,
            closeDelimiter: lines[endIdx],
            afterClose: afterClose,
            body: body,
            newline: newline
        )
    }

    private struct ParsedYAML {
        var topLevel: [String: String] = [:]
        var metadata: [String: String] = [:]
    }

    private func parseYAMLKeyValues(_ rawYAML: String) -> ParsedYAML {
        var result = ParsedYAML()
        let normalized = rawYAML.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                index += 1
                continue
            }

            // Skip indented lines outside recognized blocks
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                index += 1
                continue
            }

            guard let colonIdx = line.firstIndex(of: ":") else {
                index += 1
                continue
            }

            let key = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let rawValue = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)

            if key == "metadata" && (rawValue.isEmpty || rawValue.hasPrefix("#")) {
                index += 1
                while index < lines.count {
                    let subLine = lines[index]
                    let subTrimmed = subLine.trimmingCharacters(in: .whitespaces)
                    if subTrimmed.isEmpty || subTrimmed.hasPrefix("#") {
                        index += 1
                        continue
                    }
                    if !subLine.hasPrefix(" ") && !subLine.hasPrefix("\t") {
                        break
                    }
                    if let subColon = subTrimmed.firstIndex(of: ":") {
                        let subKey = String(subTrimmed[..<subColon]).trimmingCharacters(in: .whitespaces)
                        let subVal = String(subTrimmed[subTrimmed.index(after: subColon)...]).trimmingCharacters(in: .whitespaces)
                        result.metadata[subKey] = unquoteYAMLValue(subVal)
                    }
                    index += 1
                }
                continue
            }

            if rawValue == "|" || rawValue == "|-" || rawValue == "|+" || rawValue == ">" || rawValue == ">-" || rawValue == ">+" {
                let folded = rawValue.hasPrefix(">")
                var blockLines: [String] = []
                var blockIndent: Int?
                index += 1
                while index < lines.count {
                    let subLine = lines[index]
                    if subLine.trimmingCharacters(in: .whitespaces).isEmpty {
                        blockLines.append("")
                        index += 1
                        continue
                    }
                    let leadingCount = subLine.prefix(while: { $0 == " " }).count
                    if leadingCount == 0 {
                        break
                    }
                    let indent = blockIndent ?? leadingCount
                    blockIndent = indent
                    let dropCount = min(indent, subLine.count)
                    blockLines.append(String(subLine.dropFirst(dropCount)))
                    index += 1
                }
                let joined: String
                if folded {
                    joined = blockLines
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                } else {
                    joined = blockLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                }
                result.topLevel[key] = joined
                continue
            }

            result.topLevel[key] = unquoteYAMLValue(rawValue)
            index += 1
        }

        return result
    }

    private func unquoteYAMLValue(_ value: String) -> String {
        var v = value
        if v.count >= 2 && ((v.hasPrefix("\"") && v.hasSuffix("\"")) || (v.hasPrefix("'") && v.hasSuffix("'"))) {
            v = String(v.dropFirst().dropLast())
            v = v.replacingOccurrences(of: "\\\"", with: "\"")
                 .replacingOccurrences(of: "\\n", with: "\n")
        } else if let commentRange = v.range(of: " #") {
            v = String(v[..<commentRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        }
        return v
    }

    private static func isValidSpecName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 64 else { return false }
        if name.hasPrefix("-") || name.hasSuffix("-") || name.contains("--") {
            return false
        }
        return name.unicodeScalars.allSatisfy { s in
            (s.value >= 0x30 && s.value <= 0x39) || // 0-9
            (s.value >= 0x61 && s.value <= 0x7A) || // a-z
            s.value == 0x2D                         // -
        }
    }
}
