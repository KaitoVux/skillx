# SkillX

**SkillX** is an open-source, native macOS SwiftUI (Swift 6, macOS 15+) desktop utility for inspecting, deduplicating, mounting, versioning, and monitoring `agentskills.io` (`SKILL.md`) skills across AI coding agents—with strict zero-conflict coexistence alongside **AgentKit (`ak`)** and **`npx skills`**.

## Key Features

- **Zero-Conflict Ownership Guard (Fail-Closed):** Reads `~/.agentkit/state/skill-lock.json`, `~/.agentkit/state/skill-projections/*.json`, `~/.agents/.skill-lock.json`, plugin directories, Codex `.system/` built-ins, and reverse-symlink dependencies. Externally managed skills are strictly read-only; if any external lockfile is malformed or unreadable, SkillX blocks all mutations automatically.
- **Isolated Canonical Store (`~/.skillx/library/`):** Move unmanaged local skills into a single Git-backed canonical store (`0700` permissions, strict `.gitignore` excluding `.env*` & keys) and mount clean symlinks across Claude Code, Agents Shared, Antigravity CLI, Gemini Config, Codex, OpenCode, Cursor, or custom roots.
- **Full-Tree Drift Detection & Side-by-Side Diff:** SHA-256 hashes both `SKILL.md` and every bundled script/reference file, highlighting diverged sibling files with a side-by-side line diff.
- **Lazy Directory Tree + Inline Preview + Quick Look:** Inspect bundled `scripts/` (`exec` badge on POSIX `+x`, `#!`, Mach-O, and script files), preview Rendered/Raw Markdown safely (`https://`-only links), and press `Space` for native macOS Quick Look.
- **Local Git Version History & 1-Click Rollback:** Save versioned snapshots with lossless YAML frontmatter patching and restore prior versions without leaving ghost files or losing dirty edits.
- **4-Bucket Context Token Budget & MenuBarExtra:** Track per-agent startup metadata token overhead (`AgentKit Base`, `Other External`, `SkillX Library`, `Unmanaged Local`) and switch SkillX Profiles directly from the macOS menu bar.

## Build & Run

Requires macOS 15+ and Swift 6+ (Xcode 16+ / Command Line Tools).

```bash
# Run unit & zero-conflict invariance tests
swift test

# Build & launch in development
swift run SkillXApp

# Package a signed standalone dist/SkillX.app (add --dmg for SkillX.dmg)
./scripts/bundle-app.sh
```

## Architecture

- `Sources/SkillXCore/`: Pure Swift 6 library (zero SwiftUI dependencies) containing domain models, `FrontmatterParser`, `OwnershipDetector` pipeline, `DirectoryScanner`, `DriftAnalyzer`, `TokenEstimator`, `FSEventsWatcher`, `OperationCoordinator`, `PreflightGuard`, safe filesystem operations, and `GitHistoryService`.
- `Sources/SkillXApp/`: Native macOS SwiftUI 3-column `NavigationSplitView`, Inspector tabs, Context Budget dashboard, Dry-Run modal sheets, `MenuBarExtra`, and `Settings` window.
- `Tests/SkillXCoreTests/`: Swift Testing suites covering path safety, fail-closed lockfiles, reverse-symlink protection, `.env` exclusion, Git rollback, and SHA-256 zero-conflict invariance.

## License

MIT License — see [LICENSE](LICENSE).
