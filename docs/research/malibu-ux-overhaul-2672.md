# Malibu.app UX Overhaul Research & Design Decision (Related: #2672)

Date: 2026-12-06  
Scope: Malibu.app UX overhaul (#2672, including Usage persistence merged from #2669)

## 1. Competitor UX Matrix

We analyzed eight desktop/agent/runtime apps across navigation, chat presentation, agent/tool/MCP setup, coding-agent launch, settings, usage analytics, and model download confirmation:

| App | Navigation & Window Model | Chat UX & Thinking | Agent / Tools / MCP Setup | Coding Agent Launch | Settings & Telemetry | Usage & Downloads |
|---|---|---|---|---|---|---|
| **Claude Code** | Single-surface terminal/IDE workspace | Editorial prose, zero sender chrome, inline collapsible `Thinking...` accordion, clickable file links | CLI wizard (`claude mcp add`) + `~/.claude.json` / `.mcp.json` | Native self-hosted CLI | Minimal; raw metrics hidden unless inspected | Token totals inline only when requested |
| **Cursor** | Single IDE window, tabbed Settings (`Cmd+,`) | Hover-only message actions (`Copy`, `Retry`, `Edit`), inline collapsible thinking | `Settings -> Tools & MCP`: `+ Add new MCP server` form (Name, stdio/HTTP, command/URL) + `mcp.json` | Built-in agent / Composer | Clean defaults; advanced options tucked away | Usage in dedicated account view |
| **LM Studio (0.4.x)** | Single window; User vs. Developer mode toggle | Clean chat + collapsible reasoning traces; tool-call confirmation dialogs | Right sidebar `Program` tab -> `mcp.json` + visual server list; pre-approved tool rules | Local server tab (`OpenAI` / `Anthropic` compatible) | User mode hides raw knobs; Developer mode reveals server & load parameters | Pre-download size/fit check before pulling weights |
| **Ollama (macOS)** | Menu-bar daemon + single desktop window | Clean local chat; explicit thinking visibility controls | Focused chat/model defaults without raw sampling forms | `ollama launch claude` / `codex` + dedicated `Apps` tab toggles | Minimal settings; sensible context defaults | Clear model download progress & status |
| **oMLX** | Native SwiftUI menu-bar popover + dashboard | Focused server telemetry, zero web-wrapper bloat | API-key + endpoint copy cards | Auto-generated launch snippets for Claude Code, Cursor, Codex | Clean port/runtime toggles | Persistent SQLite stats (7/30/90d, per-model, heatmap) visible even while restarting/idle |
| **mlx-serve / MLX Studio** | Native Apple Silicon Swift workspace | Fast streaming, inline tool-call pills | Raw tool parsers tucked out of default chat | Local OpenAI/Anthropic endpoints on loopback | Hardware memory & KV cache controls | Live tok/s + TTFT metrics |
| **Jan** | Single window sidebar (`Threads`, `Hub`, `Settings`) | Thread-first chat, clean prose | `Settings -> MCP Servers` (`stdio`/`HTTP`/`SSE`), tool permissions | Local `localhost:1337` API | Engine & hardware settings grouped cleanly | Local thread storage + hub size display |
| **Msty Studio** | Modular desktop workspace | Agent Mode toggles inside Chat | Scoped Agent Modes + MCP integrations | Local & network provider switching | Structured tabs | Explicit download sizes before pull |

---

## 2. Explicit Stay / Merge / Go Decision

### Sidebar & Top-Level Windows
- **Single Main Window (`DashboardWindow`):** Keep `NavigationSplitView` (`820x560` min, `1120x760` default) alongside lightweight `QuickAskPanel` (`Option-Space`) and `MenuBarGlance` popover.
- **Diagnostics (`DiagnosticsScreen`):** **FOLD** into `Settings` as a dedicated `Diagnostics` tab (`General | Tools & MCP | Provider & Payout | Diagnostics`).
- **Connected Apps (`ConnectedAppsScreen` + `LocalAPIQuickConnectView` + `TerminalScreen`):** **MERGE** into a single app-first **`Apps`** screen (`This Mac` vs. `Malibu Network` target per app, with embedded `SwiftTerm` session tabs). Remove the duplicate Settings sheet and unused standalone `ProviderScreen`.
- **Onboarding `.live` stub:** **GO** — replace hardcoded placeholder cards and disabled `Add wallet` button with a direct completion transition into the main window.
- **Settings trimming:** **GO** on single-option `Update channel` picker and redundant prose paragraphs; replace `Updates & About` with a single status line (`Malibu v<version> · Updates automatically` or live update status). Add an in-app **Updates / News** button in the window chrome.

### Agent Mode, Agents, Tasks, and Swarms
- **Chat Agent Mode:** **STAY** inside `Chat` (matches Cursor, Claude Code, Jan, and LM Studio).
- **Named `Agents`, scheduled `Tasks`, and multi-agent `Swarms`:** **MERGE** three separate sidebar items into one always-visible **`Automations`** sidebar item with a segmented tab switcher (`Swarms | Agents | Tasks`, defaulting to `Swarms`). Existing user agents and scheduled tasks remain immediately accessible without gating behind Developer Mode, while cutting two top-level sidebar slots.
- **Chat & Agent Settings (`ChatSettingsForm`, `AgentEditor`):**
  - Keep Preset/Name, System Instructions, Model/Folder, and MCP Servers at the top level.
  - **MOVE** raw sampling fields (`Temperature`, `Top P`, `Top K`, `Seed`, `Stop sequences`, `Output tokens`) behind a collapsed-by-default `Advanced sampling` disclosure with `Reset to defaults`.
  - **UPGRADE** MCP server setup to a shared `AddMCPServerSheet` offering both a guided `Form` (`Filesystem`, `GitHub`, `Fetch`, `Custom` starter templates; `stdio` vs. `HTTP`; `Browse Binary...`; structured args/env rows) and `Paste JSON` (`mcpServers` import).

---

## 3. Best-of-3 Swarm & Independent Judge Verdict

Three competing design proposals were produced independently and scored by an independent Judge on a 100-point rubric:

| Criterion | Max | Proposal A (Claude-Code Minimalist) | Proposal B (LM Studio + Cursor Workstation) | Proposal C (oMLX Native macOS HIG) |
|---|---:|---:|---:|---:|
| Checklist Completeness (#2672 + #2669) | 25 | 18 | **22** | 20 |
| UX Clarity, Simplicity & Friction Reduction | 25 | 18 | **21** | 19 |
| Competitor Synthesis & Consolidation | 15 | 10 | **13** | 12 |
| Native macOS SwiftUI Craft & 820px/1280px Fit | 15 | 11 | **13** | 13 |
| Safety, Honesty & Maintainability | 20 | 14 | 16 | **18** |
| **Total** | **100** | **71** | **85 (Winner)** | **82** |

### Winning Design Blueprint (Proposal B + Surgical Upgrades from Proposal C)
1. **Structure:** 7+1 sidebar (`Chat`, `Apps`, `Create`, `Models`, `Usage`, `Earn`, `Automations` + pinned `Settings`), 4-tab trimmed `Settings` (`General | Tools & MCP | Provider & Payout | Diagnostics`), `Developer mode` toggle in `General`, single-line auto-update row, and trailing window-chrome **Updates / News** popover (`256 KiB` cap, ETag cache, HTTPS validation, offline fallback).
2. **Apps (Unified Coding Agents):** App-first flow (`Pick app -> Pick This Mac or Malibu Network -> Launch`). `ServeCommand` provisions `0600` `local-api.key` automatically in Earn mode while keeping `local_only: false` and buyer-first preemption; in-place `"Enable Local API"` or `"Add buyer key"` controls appear right where needed. All Keychain, `ManagedPrivacyConsumer`, `ConnectedConfigTransaction`, and no-bypass-flag invariants remain enforced.
3. **Earn:** Five primary signals only (status pill + pause control, 4-tile Today/Week/Lifetime/Last request KPI strip, current model + wallet pill). MALIBU beta points rules, SPEC-021 §3 truth disclosures, trust-tier explanation, beta payout notes, earlier models, reward activity, and provider details move behind collapsed disclosures.
4. **Automations & MCP:** Always-visible `Automations` (`Swarms | Agents | Tasks`, defaulting to `Swarms`), collapsed `Advanced sampling` disclosure, and shared `AddMCPServerSheet` (`Form` with starter templates + `Browse Binary...`, and `Paste JSON`).
5. **Create:** Stat-only `isInstalledOnDisk()` check in `/v1/status`; pre-download confirmation sheet showing `stabilityai/sdxl-turbo`, `~6.94 GB` (13 files), rough download ETA, and earning-pause warning before downloading any weights; honest `ContentUnavailableView` when `Malibu Network` is selected (since the gateway has no `/v1/images/generations` route).
6. **Chat:** Editorial `740pt` column, no `"You"`/`"Malibu"` sender labels or empty header gap, `Read aloud` moved out of inline replies to hover overflow/context menu (retaining `Cmd-Shift-R`), `N tokens · N tok/s` gated by `Developer mode`, hover-only `Copy` / `Edit` / `Regenerate` with persistent `< 1/2 >` branch switcher when multiple versions exist, and sleek inline `Thinking` strip with a 2pt hairline rail.
7. **Usage (#2669):** Shared `LocalUsageStore` compiled into the app with `init?(readOnlyPath:)` enforcing `O_RDONLY | O_NOFOLLOW`, `fstat` regular/owner verification, `SQLITE_OPEN_READONLY`, and `PRAGMA query_only = ON`. All-Time, 7/30d history, per-model breakdown, and 24-hour heatmap always render from disk when `/v1/local/usage` is unreachable, while live fields explicitly name the engine state (`Model loading…`, `Serving paused`, `Engine not running`).
