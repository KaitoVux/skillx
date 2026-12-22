<div align="center">

<img src="docs/screenshots/app-icon.png" alt="SkillX App Icon" width="112" height="112" />

# SkillX

**Native macOS control plane for `agentskills.io` (`SKILL.md`) Agent Skills**

Inspect, deduplicate, symlink, version, and monitor your local AI coding skills across Claude Code, Codex, Antigravity, Gemini, OpenCode, and Cursor — with strict zero-conflict coexistence alongside **AgentKit (`ak`)** and **`npx skills`**.

[![Platform](https://img.shields.io/badge/macOS-15%2B-0F172A?style=flat-square&logo=apple&logoColor=white)](https://github.com/KaitoVux/skillx)
[![Swift](https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white)](https://www.swift.org)
[![Zero Dependencies](https://img.shields.io/badge/Dependencies-Zero-16A34A?style=flat-square)](Package.swift)
[![License: MIT](https://img.shields.io/badge/License-MIT-3B82F6?style=flat-square)](LICENSE)

[Features](#-features) · [Screenshots](#-screenshots) · [Safety Guarantees](#-zero-conflict--security-guarantees) · [Install & Build](#-install--build) · [Architecture](#-architecture)

<br />

<img src="docs/screenshots/hero-overview.png" alt="SkillX Main Window — 3-Column Inspector & Agent Mount Matrix" width="100%" />

</div>

---

## Why SkillX?

If you use multiple AI coding agents on macOS, your `~/.claude/skills`, `~/.agents/skills`, `~/.codex/skills`, `~/.gemini/*/skills`, and `~/.config/opencode/skills` folders quickly turn into a maze of duplicated folders, silently diverged scripts, broken symlinks, and bloated system-prompt token overhead.

**SkillX** solves this without stepping on external managers:

- **One isolated canonical store (`~/.skillx/library/`):** Move your own local skills into a Git-backed library once and toggle clean symlinks per agent or per Profile.
- **Strict read-only guard for external managers:** AgentKit (`ak`), `npx skills` CLI, plugin directories, Codex `.system/` built-ins, and reverse-symlink dependencies are automatically locked read-only.
- **Native macOS speed:** Pure Swift 6 + SwiftUI with zero third-party packages and zero Electron/WebView overhead. Full parallel SHA-256 scans across 170+ skills complete in ~220–300 ms.

---

## Supported Agent Runtimes

| Agent | Skills Directory | Shared-Root Awareness | Symlink Mounts |
| --- | --- | --- | :---: |
| **Claude Code** | `~/.claude/skills` | — | Yes |
| **Agents Shared** | `~/.agents/skills` | Shared cross-agent hub | Yes |
| **Antigravity CLI** | `~/.gemini/antigravity-cli/skills` | — | Yes |
| **Gemini Config** | `~/.gemini/config/skills` | — | Yes |
| **Codex** | `~/.codex/skills` | Inherits `~/.agents/skills` (`+ Shared` dedup) | Yes |
| **OpenCode** | `~/.config/opencode/skills` | — | Yes |
| **Cursor** | `~/.cursor/skills` | — | Yes |
| **Custom Roots** | Configurable in Settings (`⌘,`) | Validated by canonical denylist | Yes |

---

## ✨ Features

- **3-Column Native macOS Interface:** Translucent sidebar with compact **Workspace Scope Switcher (`Global (~)` + Registered Projects)**, searchable skill list (`⌘F`), ownership & Git pills (`SX`, `Repo`, `Git`, `Shadow`, `ak`, `CLI`, `Built-in`, `Local`), and a 4-tab inspector (`Overview & Mounts`, `Diff & Sync`, `Files`, `History`).
- **Project-Scope Skill Management:** Register local repositories manually (folder picker or drag-and-drop), inspect `.claude/skills`, `.agents/skills`, `.codex/skills`, `.opencode/skills`, `.cursor/skills`, and `.gemini/skills`, mount `~/.skillx/library/` skills in configurable **Personal Symlink (+ worktree-safe `<gitCommonDir>/info/exclude`)** or **Install Copy (Team-shared)** mode, **Promote** project skills to Global Library without mutating repo files, and **Sync** skills across agents inside the same project via **Relative Symlinks** (`../../.agents/skills/<name>`) or **Copy**.
- **Agent Mount Matrix & Profiles:** Live per-agent symlink switches for `SkillX Library` skills, automatic `+ Shared` redundancy hints for Codex, and 1-click Global Profile switching from the toolbar or **Menu Bar companion (`MenuBarExtra`)**.
- **Full-Tree Drift Detection & Side-by-Side Diff:** Streaming CryptoKit SHA-256 hashes both `SKILL.md` and every sibling script/reference file, with a side-by-side line diff and 1-click consolidation into `~/.skillx/library/` or intra-project agent sync. *(External `ak-*` skills are intentionally excluded from drift noise.)*
- **Lazy File Tree, Inline Preview & Quick Look:** Audit bundled `scripts/` before enabling a skill — flags executable scripts/binaries (`+x`, `#!`, Mach-O, `.py`/`.sh`/`.ts`), blocks escaping symlinks, toggles Rendered/Raw Markdown, and opens native macOS Quick Look with `Space`.
- **Local Git Version History & 1-Click Rollback:** Save versioned snapshots with lossless YAML frontmatter patching and restore prior versions cleanly (auto-snapshotting dirty edits and removing post-commit ghost files while preserving ignored `.env` files).
- **4-Bucket & Effective Total Context Token Budget:** Estimates per-agent startup metadata token load split across **AgentKit (`ak`)**, **Other External**, **SkillX Library**, and **Unmanaged Local** in Global scope, and **Effective Total (`Global + Project`)** with per-agent shadowing deduplication in Project scope.
- **Live Scoped `FSEvents` Monitoring:** Debounced macOS `FSEventStream` refreshes automatically on external edits while filtering `.git/` and unrelated project source churn.

---

## 📸 Screenshots

### Context Budget & Health Dashboard
Track per-agent startup metadata tokens across 4 ownership buckets (including Codex's inherited `~/.agents/skills` load) and jump directly to health or drift findings.

<img src="docs/screenshots/context-budget.png" alt="SkillX Context Budget and Health Dashboard" width="100%" />

### Collapsible File Tree & Safe Markdown Preview
Inspect every file inside a skill folder lazily with rendered Markdown (code blocks, tables, lists), raw line-numbered source, executable badges, and `Space` Quick Look.

<img src="docs/screenshots/files-tree.png" alt="SkillX Files Tree and Rendered Markdown Preview" width="100%" />

### Local Git Version History & Rollback
Every skill moved into `~/.skillx/library/` gets an isolated local Git timeline with lossless YAML `version` bumping, snapshot diffing, and 1-click restore.

<img src="docs/screenshots/history-versioning.png" alt="SkillX Local Git Version History" width="100%" />

---

## 🛡 Zero-Conflict & Security Guarantees

| Protection | How SkillX Enforces It |
| --- | --- |
| **Fail-Closed Ownership Guard** | Reloads `~/.agentkit/state/skill-lock.json`, `skill-projections/*.json`, `~/.agents/.skill-lock.json`, and project-scoped `<project>/skills-lock.json` & `<project>/.agentkit/state/*` live before every mutation. Corrupt lockfiles fail closed strictly per scope. |
| **Project Scope Isolation & Git Hygiene** | Verifies every project agent root resolves strictly inside the canonical project root; `Safe Delete` in project scope never touches `~/.skillx/library/` or global mounts; personal symlinks use worktree-safe, hash-namespaced `<gitCommonDir>/info/exclude` blocks without touching team `.gitignore`; `git` probes disable `core.fsmonitor` and hooks. |
| **Reverse-Symlink Protection** | If a protected external symlink points to a local directory (e.g., `computer-use -> orca-computer-use`), the target directory is automatically locked read-only. |
| **Credential & `.env` Hygiene** | `~/.skillx/`, `library/`, and `backups/` enforce POSIX `0700`; `settings.json` & `profiles.json` write atomically with `0600`; `~/.skillx/library/.git` installs a hardened `.gitignore` blocking `.env*`, `*.pem`, `*.key`, `*.p12`, and `*.sqlite` — plus Dry-Run `SECRET` warnings. |
| **Atomic, Reversible Mutations** | `Move to Library…`, `Detach…`, `Delete…`, and loose-copy conflict replacements run behind fingerprint-verified Dry-Run plans with backup/Trash (`NSFileManager.trashItem`) and LIFO undo rollback on mid-flight errors. |
| **Safe Symlink & Editor Handling** | Symlink removals use POSIX `unlink()` (never `removeItem`). Opening files always targets an explicit text-editor bundle ID (VS Code, Cursor, Zed, TextEdit) rather than raw `NSWorkspace.open(url)`. |

---

## 🚀 Install & Build

Requires **macOS 15+ (Sequoia)** and **Swift 6.0+** (Xcode 16+ or Xcode Command Line Tools).

```bash
# Clone the repository
git clone https://github.com/KaitoVux/skillx.git
cd skillx

# Build a signed standalone SkillX.app (add --dmg to also create dist/SkillX.dmg)
./scripts/bundle-app.sh --dmg

# Install into /Applications and launch
ditto dist/SkillX.app /Applications/SkillX.app
open -a /Applications/SkillX.app
```

### Development & Testing

```bash
# Run the full unit, security regression & zero-conflict SHA-256 invariance suite
swift test

# Run with optional read-only real-host verification against your local agent roots
SKILLX_RUN_HOST_SMOKE=1 swift test

# Run directly from SwiftPM in development
swift run SkillXApp
```

---

## ⌨️ Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘F` | Focus skill search |
| `⌘R` | Force full rescan across all agent roots |
| `⌘1` – `⌘5` | Jump to All Skills / SkillX Library / Unmanaged / Drifted / Context Budget |
| `↑` / `↓` | Navigate skill list |
| `⌘E` | Open selected skill's `SKILL.md` in configured editor |
| `⇧⌘R` | Reveal selected skill in Finder |
| `Space` | Open native macOS Quick Look for focused file in `Files` tab |
| `⌘O` | Bring SkillX main window to front |
| `⌘,` | Open Settings (Agent registry, custom roots, default editor) |

---

## 🏗 Architecture

```text
  Agent Roots (~/.claude, ~/.agents, ~/.gemini/*, ~/.codex, ~/.config/opencode, ~/.cursor)
       │                                                       ▲
       │ Read-Only Parallel Scan + Debounced FSEvents          │ POSIX unlink() + Symlink
       ▼                                                       │
  DirectoryScanner ──▶ CompositeOwnershipResolver ──▶ AppStore (@MainActor @Observable)
       │                (AgentKit + Skills CLI +               │
       │                 Plugins + .system + rev-link)         ▼
       ▼                                              OperationCoordinator (actor)
  DriftAnalyzer + TokenEstimator (4 buckets)                    │
                                                      PreflightGuard (fail-closed)
                                                                │
                                                      ~/.skillx/library/ (0700 + Git)
                                                      ~/.skillx/backups/ (0700)
```

| Module | Path | Responsibility |
| --- | --- | --- |
| **`SkillXCore`** | [`Sources/SkillXCore/`](Sources/SkillXCore) | Pure Swift 6 library (zero SwiftUI imports): domain models, `RootPathValidator`, `FrontmatterParser`, `OwnershipDetector` pipeline, `DirectoryScanner`, `DriftAnalyzer`, `TokenEstimator`, `FSEventsWatcher`, `OperationCoordinator`, `PreflightGuard`, safe filesystem operations, and `GitHistoryService`. |
| **`SkillXApp`** | [`Sources/SkillXApp/`](Sources/SkillXApp) | Native macOS SwiftUI app: 3-column `NavigationSplitView`, brand icons, Inspector tabs, Context Budget dashboard, Dry-Run sheets, `MenuBarExtra`, and `Settings`. |
| **`SkillXCoreTests`** | [`Tests/SkillXCoreTests/`](Tests/SkillXCoreTests) | 49 Swift Testing checks covering path safety, POSIX symlink traversal guards, fail-closed global & project lockfiles, reverse-symlink guards, `.env` exclusion, Git worktree `info/exclude`, Git rollback, Codex shared-root inheritance, Effective Total budget, and zero-conflict SHA-256 invariance. |
| **Design Docs** | [`docs/`](docs) | [UI/UX Design Spec](docs/ui-ux-design-spec.md), [Global Prototype](docs/ui-ux-prototype.html), and [Project-Scope Prototype](docs/ui-ux-prototype-project-scope.html). |

---

## 📄 License

Released under the [MIT License](LICENSE).
