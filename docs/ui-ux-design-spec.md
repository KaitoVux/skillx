# SkillX — macOS Native SwiftUI UI/UX Design Specification

**Version:** 1.0 (Pre-Implementation Review Draft)  
**Target Platform:** macOS 15+ (Sequoia) / macOS 26 (Tahoe) — Apple Silicon & Intel  
**Stack:** Native SwiftUI (Swift 6) + AppKit interop where needed (`NSWorkspace`, `FSEvents`)  
**Distribution:** Open-source `.dmg` / Homebrew Cask (Non-sandboxed)

---

## 1. Design Philosophy & Visual Direction

SkillX is a **precision developer utility**, not a marketing dashboard. Its visual language follows Apple's macOS Human Interface Guidelines (HIG) for pro tools (like Xcode Organizer, Tower, Proxyman, and Raycast):

1. **Native First, Zero Webview Feel:** Standard 3-column `NavigationSplitView`, translucent vibrancy sidebar (`.ultraThinMaterial` / `.sidebar`), standard window toolbar chrome, SF Pro + SF Mono typography, and SF Symbols exclusively (no emoji as structural UI icons).
2. **Safety Made Visible (Anti-Conflict with `ak`):** Ownership is a first-class visual primitive. Skills managed by **AgentKit (`ak`)** or external CLIs/plugins are immediately distinguishable via lock glyphs, muted read-only toggles, and explicit provenance banners—making accidental mutation impossible.
3. **Calm Information Density:** Developers manage 150+ skills across 5–7 agent directories. Lists stay scannable in 2 compact lines; deep details (YAML frontmatter, side-by-side diff, file tree) live inside progressive tabs in the inspector.
4. **Dry-Run Before Destructive / Multi-Path Mutation:** Multi-path and destructive writes (`Move to Library`, `Merge Drift`, `Detach`, `Delete to Trash`, plus loose-copy toggle conflicts) preview exact target paths, backup/Trash destination, sensitive-file warnings (`.env*`), and preflight guard checks before execution. Single-symlink Agent Matrix toggles, MenuBar Profile switches, and Git Snapshots run as preflight-guarded immediate operations.

---

## 2. Design Tokens (Light & Dark Native Parity)

### Semantic Color Palette
Maps directly to SwiftUI semantic colors + restrained semantic accents (all text/background pairs verified >= 4.5:1 WCAG AA contrast).

| Token | Dark Mode (Default Dev) | Light Mode | SwiftUI Mapping / Usage |
|---|---|---|---|
| `surface.window` | `#16181D` | `#FFFFFF` | Detail inspector canvas (`Color(nsColor: .windowBackgroundColor)`) |
| `surface.sidebar` | `#1C1F26` (vibrancy) | `#F3F4F6` (vibrancy) | Sidebar + list backing (`.ultraThinMaterial`) |
| `surface.card` | `#20242D` | `#F8FAFC` | Inspector cards, matrix table, frontmatter box |
| `surface.elevated` | `#282D38` | `#FFFFFF` | Popovers, sheets, diff header |
| `border.subtle` | `rgba(255,255,255,0.09)` | `rgba(15,23,42,0.10)` | 1px hairline dividers (`Divider()`) |
| `text.primary` | `#F3F5F9` | `#0F172A` | Skill titles, primary values (`.primary`) |
| `text.secondary` | `#9CA3AF` | `#475569` | Descriptions, paths, metadata (`.secondary`) |
| `text.tertiary` | `#6B7280` | `#94A3B8` | Token counts, timestamps (`.tertiary`) |
| `accent.primary` | `#3B82F6` | `#2563EB` | Active selection, primary CTA (`.tint` / `.accentColor`) |
| `status.synced` | `#22C55E` | `#16A34A` | SkillX-managed synced symlink, healthy badge |
| `status.drifted` | `#F59E0B` | `#D97706` | Diverged `SKILL.md`, soft token warning |
| `status.error` | `#EF4444` | `#DC2626` | Broken symlink, invalid YAML frontmatter |
| `owner.agentkit` | `#818CF8` (Indigo) | `#4F46E5` | `external:agentkit` (`ak`) lock badge & read-only banner |
| `owner.external` | `#94A3B8` (Slate) | `#64748B` | `npx skills` CLI / Plugin / Builtin protected badge |
| `diff.addBg` | `rgba(34,197,94,0.14)` | `rgba(22,163,74,0.12)` | Added lines in Side-by-Side Diff |
| `diff.delBg` | `rgba(239,68,68,0.16)` | `rgba(220,38,38,0.10)` | Removed lines in Side-by-Side Diff |

### Typography (macOS Native)
- **UI Font:** `SF Pro` (`.system(...)`)
  - Window/Inspector Title: `20pt Semibold` (`-0.02em`)
  - Section Header: `11pt Semibold` uppercase tracking `+0.06em` (`text.tertiary`)
  - List Row Title: `13pt Medium`
  - List Row Subtitle / Body: `12pt Regular`, line-height `1.45`
  - Micro Badges / Counts: `11pt Medium` tabular numerals (`.monospacedDigit()`)
- **Code / Paths / Diff / YAML:** `SF Mono` (`11.5pt–12pt Regular`, line-height `1.55`)

### Spacing & Layout Rhythm
- Base grid: **4pt / 8pt** (`4`, `8`, `12`, `16`, `20`, `24pt`)
- Corner radius: Cards `10pt`, Buttons/Inputs `6pt`, Badges/Pills `5pt` (or capsule for counts), Sheets `12pt`
- Minimum window size: `980 × 640pt` (default `1180 × 760pt`)
- Column widths:
  - Sidebar: `224pt` (min `200`, max `260`)
  - Skill List: `304pt` (min `260`, max `360`)
  - Inspector Detail: flexible (`min 460pt`)

---

## 3. Information Architecture & Screen Flows

### Screen 1 — Main 3-Column Window (`NavigationSplitView`)

```text
┌───────────────────┬──────────────────────────┬───────────────────────────────────────────────┐
│ ● ● ●  SkillX     │ 🔍 Search skills (⌘F)    │ [Profile: Default ▾]  [⟳ Live]  [⚙ Settings]  │
├───────────────────┼──────────────────────────┼───────────────────────────────────────────────┤
│ LIBRARY           │ [All] [Drifted] [Locked] │ plannotator-review             [Local]        │
│  All Skills   166 │                          │ Review code changes in browser...             │
│  SkillX Library 8 │ ● plannotator-review  ⚠  │                                               │
│  Unmanaged     53 │   Local · 2 agents · 92t │ ┌───────────────────────────────────────────┐ │
│  Drifted        6 │                          │ │ ⚠ Content diverged across 2 directories   │ │
│  Health Issues  3 │ 🔒 ak-brainstorm     ak  │ │ [Inspect Diff]     [Move to Library…]     │ │
│                   │   ak · 4 agents · 118t   │ └───────────────────────────────────────────┘ │
│ EXTERNAL (RO)     │                          │                                               │
│  AgentKit     105 │ ✓ clockify          SX   │ [ Overview & Mounts ] [ Diff (2) ] [ Files ] [ History ]                     │
│  Skills CLI     9 │   SX · 3 agents · 84t    │                                               │
│                   │                          │ AGENT MATRIX                                  │
│ AGENTS            │ ⚠ agent-friendly-docs    │ Claude Code   ~/.claude/skills    Copy   [○]  │
│  Claude Code  147 │   Local · 3 agents · 134t│ Agents        ~/.agents/skills    Copy   [○]  │
│  Antigravity  110 │                          │ Codex         ~/.codex/skills      —     [○]  │
│  Agents Dir   152 │                          │ Antigravity   ~/.gemini/...        —     [○]  │
│  Codex         26 │                          │ OpenCode      ~/.config/...        —     [○]  │
│  OpenCode      13 │                          │                                               │
│                   │                          │ FRONTMATTER & HEALTH                          │
│ PROFILES          │                          │ ✓ Spec valid   ~92 tokens/turn   MIT          │
│  ● Default        │                          │                                               │
│    Frontend Focus │                          │ SKILL.MD PREVIEW                              │
│    Minimal        │                          │ Rendered Markdown instructions...             │
│                   │                          │                                               │
│ TOOLS             │                          │                                               │
│  Context Budget   │                          │                                               │
└───────────────────┴──────────────────────────┴───────────────────────────────────────────────┘
```

#### Column 1 — Sidebar
- **Library:** `All Skills`, `SkillX Library`, `Unmanaged Local`, `Drifted` (amber pill badge when > 0), `Health Issues` (red/amber pill when > 0).
- **External (Read-Only):** `AgentKit (ak)` with lock icon & count (`105`), `Skills CLI & Plugins` (`9`). Clicking filters list to inspect them safely.
- **Agents:** Each configured agent shows active skill count; clicking filters the list to skills currently mounted in that agent.
- **Profiles:** Quick-select active Profile (`Default`, `Frontend Focus`, `Minimal`, `+ New Profile`). Switching a profile triggers a lightweight confirmation/toast if it will mount/unmount `skillx-managed` symlinks, while explicitly stating **`ak` skills are untouched**.
- **Tools:** `Context Budget` switches the detail pane to the Token Budget & Health Overview dashboard.
- **Footer:** Live `FSEvents` green dot + last scan timestamp.

#### Column 2 — Skill List
- Top bar: Search field (`⌘F`) + compact segmented filter chips (`All`, `Drifted`, `Owned`, `Locked`).
- Row layout (height `58pt`, generous hit target, hover background, crisp selection accent):
  - **Line 1:** Status dot (`green` synced / `amber` drifted / `red` error) + Skill Name (`13pt Medium`) + Ownership Pill (`SX` emerald, `ak` indigo with lock glyph, `CLI` slate, `Local` subtle outline).
  - **Line 2:** One-line truncated description + right-aligned agent count & estimated token cost (`~118t`, tabular digits).
- Keyboard: `↑` / `↓` changes selection immediately.

#### Column 3 — Inspector Detail
1. **Header + Ownership Guard Banner:**
   - **If `external:agentkit` (`ak`):** Indigo lock banner: *"Managed by AgentKit (`@agentkit/<id>`) via copy projection. Read-only in SkillX to prevent conflicts with `ak upgrade`."* Primary mutation actions are hidden/disabled; `Reveal in Finder` & `Copy Path` remain available.
   - **If `external:skills-cli` / `plugin`:** Slate shield banner explaining the source lockfile (`~/.agents/.skill-lock.json`), read-only by default.
   - **If `unmanaged-local`:** Actionable banner with **"Move to Library…"** CTA (and **"Compare Diff"** if drifted); destructive **`Delete…`** action available in header.
   - **If `skillx-managed`:** Emerald synced status pill (`~/.skillx/library/<name>`) + `Open in Editor`, `Reveal in Finder`, `Detach…`, and destructive **`Delete…`** (moves to macOS Trash & cleans symlinks).
2. **Tab 1 — `Overview & Mounts`:**
   - **Agent Matrix Card:** Every registered agent in a clean aligned table: Agent name, resolved path, current link state (`Symlink`, `Copy`, `ak Copy`, `Not mounted`), and native macOS `Toggle` switch.
     - For `skillx-managed`: Toggle immediately mounts/unmounts symlink (with pre-flight check).
     - For `unmanaged-local`: Toggling prompts *"Move to SkillX Library first to sync across agents?"*.
     - For `external:*` (`ak`, `skills-cli`, `plugin`, `builtin`, `dependent-symlink`): Toggle is disabled with lock glyph + tooltip explaining why.
   - **Health & Metadata Card:** Compact 3-metric strip (`Spec Status`, `Metadata Tokens / turn`, `Disk Footprint`) + YAML frontmatter key-value grid + inline lint findings (e.g., description length vs 1024-char limit, broken symlinks).
   - **`SKILL.md` Preview Card:** Clean readable Markdown body preview (max measure `72ch`) + `Open in Editor` button.
3. **Tab 2 — `Diff & Sync`:**
   - Visible for skills present in >1 directory (shows amber dot badge when diverged).
   - Pickers for **Left Source** vs **Right Source** (displaying SHA-256 short hash, modified timestamp, and file type Copy/Symlink).
   - **Side-by-Side Diff** in `SF Mono 11.5pt` with line numbers and red/green highlight gutters.
   - Action bar (disabled with lock notice if `isProtected`): **"Use Left & Move to Library…"**, **"Use Right & Move to Library…"**.
4. **Tab 3 — `Files` (Collapsible Directory Tree + Inline Preview):**
   - **Left pane (210–240pt, SwiftUI `OutlineGroup`):** True hierarchical directory tree rooted at `<skill-name>/` (built lazily on selection) with collapsible/expandable folders (`references/`, `scripts/`, nested subfolders, `assets/`), native chevron disclosure (`▸`/`▾`), indentation guide, file type icons, file sizes, and amber `exec` badge on executable scripts/binaries (POSIX `+x`, `#!`, Mach-O, `.py`, `.sh`, `.zsh`, `.command`, `.js`/`.ts`).
   - **Right pane (Inline Preview):**
     - **Markdown (`.md`):** Toggle between **Rendered** and **Raw** source.
     - **Code & Config (`.py`, `.sh`, `.ts`, `.json`, `.yaml`, `.toml`):** Read-only monospace code viewer with line numbers, `Copy`, and `Open in Editor` (always via explicit text-editor bundle ID, never raw `NSWorkspace.open`).
     - **Images / PDF / Binary:** Inline image preview or SwiftUI native **Quick Look (`.quickLookPreview`, shortcut `Space` scoped to Files tree)**; files >512 KB show metadata + `Quick Look` to keep memory ultra-low.
     - **Security benefit:** Lets developers quickly audit bundled `scripts/` before enabling or moving an untrusted skill to the library.
5. **Tab 4 — `History` (Git-Backed Versioning for `~/.skillx/library/`):**
   - **For `skillx-managed` skills:** Shows current frontmatter `version` + short SHA-256 content hash, **"Save Snapshot…"** action (bumps optional `version` + writes a local Git commit in `~/.skillx/library/`), and a chronological list of snapshots with **Diff vs Current** and **1-Click Restore (Rollback)**.
   - **For `unmanaged-local` skills:** Prompts to **Move to Library…** to enable automatic Git-backed version history & rollback.
   - **For `external:agentkit` / `external:skills-cli`:** Read-only version & digest display noting external management (e.g., `kit:engineer v0.2.0`).
   - *Note:* Manual user-level locking is intentionally omitted in v1 to keep locking strictly reserved for external managers (`ak`, `npx skills`, plugins).

---

### Screen 2 — Context Budget & Health View
Accessible from Sidebar (`Context Budget`) without leaving the main window:
- **Summary KPI Strip:** Total Unique Skills, User-Managed vs Protected (`ak`), Active Drifts, Total Health Issues.
- **Per-Agent Metadata Token Budget (4-Segment Stacked Horizontal Bars):**
  - Visually breaks down each agent's system-prompt metadata overhead into 4 distinct segments:
    - **AgentKit (`ak`) Base** (Indigo) — fixed baseline managed by `ak`
    - **Other External (CLI & Plugins)** (Slate) — `npx skills`, plugins, and built-ins
    - **SkillX Library** (Emerald) — controlled via Profiles
    - **Unmanaged Local** (Amber) — loose copies
  - Shows exact token estimate (e.g., `Claude Code: ~16,420 tokens · 147 skills`) and soft threshold marker so the user can see immediately which agent is overloaded.
- **Actionable Health Checklist:** Grouped list of broken symlinks, frontmatter spec errors, oversized descriptions (>1024 chars), and drifted user skills—each row jumps directly to that skill in the inspector.

---

### Screen 3 — Move to Library Dry-Run Preview Sheet (Modal)
Triggered whenever the user clicks **"Move to Library…"** or **"Use Left/Right & Move to Library…"**:
- Subtitle: *"Stores 1 canonical copy in `~/.skillx/library/` and symlinks it to selected agents."*
- **Step 1 — Canonical Source:** Shows which copy becomes `~/.skillx/library/<name>`.
- **Step 2 — Target Agent Mounts:** Checkboxes for each enabled symlink-capable agent (pre-checked where the skill currently exists).
- **Step 3 — Exact Filesystem Plan (Dry-Run):** Monospace operation log previewing:
  - `COPY` dereferenced source → `~/.skillx/library/<name>` (strict `.gitignore` excludes `.env*` & keys from Git)
  - `BACKUP` existing real copies → `~/.skillx/backups/<timestamp>/<name>/`
  - `SYMLINK` target agent dirs → `~/.skillx/library/<name>`
  - `SECRET` warning banner if `.env*` or private key files are detected inside the skill folder
  - `GUARD` fail-closed lockfile & reverse-symlink verification
- **Footer:** `Cancel` (`Esc`) + `Confirm & Move to Library` (`⌘↩`).

### Screen 3b — Safe Delete Dry-Run Sheet (Modal)
Triggered when the user clicks **`Delete…`** on any **unlocked** skill (`SkillX Library` or `Unmanaged Local`). Never shown for `ak` or external CLI skills.
- **Exact Filesystem Plan (Dry-Run):**
  - `TRASH` canonical folder (or loose local copies) → macOS **Trash** (`NSFileManager.trashItem`, recoverable via Put Back).
  - `CLEANUP` remove symlinks pointing to this skill across all agent roots (zero broken symlinks left behind).
  - `GUARD` re-verify path is not tracked by `~/.agentkit/state/skill-lock.json` before executing.
- **Footer:** `Cancel` (`Esc`) + destructive **`Move to Trash`**.

---

### Screen 4 — Menu Bar Companion (`MenuBarExtra`)
Lightweight `300pt` popover from the macOS menu bar:
- Header: `SkillX` + `FSEvents Live` green indicator.
- **Active Profile Switcher:** Radio list (`Default`, `Frontend Focus`, `Minimal`) with active skill count (`8 SkillX + 105 ak`).
- **Agent Quick Pulse:** Compact per-agent row showing active skills + token estimate.
- **Alerts (only when >0):** Clickable pill e.g. `6 drifted skills need review` → opens Main Window directly on `Drifted`.
- Footer: `Open SkillX (⌘O)` · `Rescan (⌘R)` · `Quit`.

---

## 4. Interaction, Keyboard Shortcuts & Accessibility

| Shortcut | Action |
|---|---|
| `⌘F` | Focus skill search field |
| `⌘R` | Force full rescan across all agent roots |
| `⌘1` – `⌘5` | Jump to All / SkillX / Unmanaged / Drifted / Context Budget |
| `↑` / `↓` | Navigate skill list |
| `⌘E` | Open selected skill's `SKILL.md` in default editor |
| `⇧⌘R` | Reveal selected skill in Finder |
| `⌘,` | Open Settings (Agent registry paths, custom roots, editor preference) |
| `Space` | Open native macOS Quick Look preview for focused file in `Files` tab |
| `Esc` | Dismiss active sheet / clear search |

### Accessibility & Motion
- **SF Symbols only:** Consistent `1.5pt` stroke weight, baseline-aligned with labels; every icon-only toolbar button includes `.help(...)` tooltip and `.accessibilityLabel(...)`.
- **Never color-only status:** Synced (`checkmark.circle.fill`), Drifted (`exclamationmark.triangle.fill`), Locked (`lock.fill`), Error (`xmark.octagon.fill`) always pair color with distinct iconography and text.
- **Transitions:** Fast native spring/ease (`150–220ms`), honoring `@Environment(\.accessibilityReduceMotion)`.

---

## 5. Interactive Prototype

- **Global Scope:** Open [ui-ux-prototype.html](./ui-ux-prototype.html) in Safari or Chrome to click through Global screens, Light/Dark mode, Agent Matrix mounts, Side-by-Side Drift Diffs, Move to Library Dry-Run sheet, Profiles, and Read-Only AgentKit (`ak`) lock guard.
- **Project Scope:** Open [ui-ux-prototype-project-scope.html](./ui-ux-prototype-project-scope.html) to click through the compact 1-row Workspace Scope Switcher (`Global (~)` + manually registered Projects), configurable Library-to-Project Mount (`Personal Symlink + .git/info/exclude` vs `Install Copy`), non-destructive Promote to Global Library, configurable Intra-Project Sync (`Relative Symlink` vs `Copy`), Scoped Safe Delete, Project Settings, and Effective Total (`Global + Project`) Context Budget.
