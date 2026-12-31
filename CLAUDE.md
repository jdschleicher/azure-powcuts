# Claude Code Assistant Instructions — azure-powcuts

## Project Overview

**azure-powcuts** is a PowerShell suite for Azure DevOps work items, Azure / Entra resources, two local dashboards, and work timers. It is dot-sourced into the user's `$profile`, so an error here breaks every PowerShell terminal they open.

There is **no compiler and no build step**. The gates are: every file parses, new files are in the entry point, the Pester check passes, and the user verifies behavior in a fresh terminal.

It was extracted from [bashcuts](https://github.com/jdschleicher/bashcuts). `bashcuts#N` in older commits, and bare `#N` in code comments and docs from before the move, are issues in that repo. The remaining extraction work is tracked in jdschleicher/bashcuts#284.

## Quick Command Reference

```bash
# Parse every .ps1 (exits 1 on a syntax error)
pwsh -NoProfile -File tests/check_parse.ps1

# Pester check
pwsh -NoProfile -Command "Invoke-Pester ./tests"

# Load the suite on its own, without the user's profile
pwsh -NoProfile -NoExit -Command ". ./azure_powcuts_home.ps1"
```

## CRITICAL RULES — NO EXCEPTIONS

### After Every Code Change

1. **Parse** — run `tests/check_parse.ps1`. Zero errors. Don't use a bare `ParseFile(...) | Out-Null` one-liner: it discards the error list and passes on broken files.
2. **Wire-up** — a new file under `powcuts_by_cli/` must be added to the list in `azure_powcuts_home.ps1`, after anything it uses at load time.
3. **Side-effect audit** — code outside a function body runs on every shell startup. No new output, network calls, or sleeps there.
4. **Verification plan** — tell the user what to type in a fresh PowerShell terminal to confirm the change.

### Naming Mandates

- Public Azure commands are `az-Verb-Noun` with an approved verb (`Get-Verb`), such as `az-Show-Assigned`. Tab completion on the prefix is how users find them.
- Private helpers are `Verb-Noun` with a domain prefix on the noun (`Get-AzDevOpsPlatform`). They may use unapproved verbs.
- `az-help` is an intentional exception. Don't rename it.
- Don't rename the cache folders `~/.bashcuts-az-devops-app/` and `~/.bashcuts-az-resources-app/`, or `BASHCUTS_NO_SPINNER`. Existing users depend on them.
- Don't change the profile block markers `# >>> azure-powcuts >>>` / `# <<< azure-powcuts <<<` in `azdevops_setup.ps1`. Setup finds its block in existing users' profiles by them.

### Code Style Mandates

- **No `Write-Host` for data (PowerShell)** — `Write-Host` cannot be captured or piped. Use it only for user-facing status messages. For values the caller might want to consume, use `Write-Output`, plain expressions, or `return`.
- **No in-script aliases (PowerShell)** — inside committed `.ps1` files prefer full cmdlet names (`Where-Object` over `?`, `ForEach-Object` over `%`, `Get-ChildItem` over `ls`/`gci`).
- **Never re-wrap a typed collection in `@()` (PowerShell)** — once you've built a `[System.Collections.Generic.List[object]]` (or any typed collection), do **not** pass its result through the `@()` array-subexpression. `@()` forces the list into a **fixed-size `[object[]]`**, and the next `.Add()` on that result throws `Collection was of a fixed size` / `does not contain a method named 'Add'` at runtime — a footgun that keeps getting reintroduced. The `List` already exposes `.Count` and enumerates (and PowerShell unrolls it on output exactly like an array), so return it as-is. Only cast `[object[]]$records` when a downstream `[object[]]`-typed parameter genuinely needs an array — and even then the parameter binder usually coerces a `List` for you, so prefer passing the `List` directly. **Bad:**
  ```powershell
  $records = New-Object System.Collections.Generic.List[object]
  # ... $records.Add(...) ...
  $roster = @($records)          # now a fixed-size object[]; a later .Add() blows up
  Save-AzDevOpsTeamCache -Members $roster
  return $roster
  ```
  **Good:**
  ```powershell
  $records = New-Object System.Collections.Generic.List[object]
  # ... $records.Add(...) ...
  Save-AzDevOpsTeamCache -Members $records   # [object[]] param coerces the List
  return $records
  ```
  Reserve `@(...)` for the cases it's actually meant for: normalizing an *unknown* return (scalar / `$null` / array) to an array so `.Count` and `foreach` are safe (`$roster = @(Get-AzDevOpsTeam)`), or producing an empty array (`return @()`). It is not a no-op finisher to slap on a `List` you already control.
- **Build paths with `Join-Path`** — the suite runs on Windows, macOS, and Linux. Resolve files in this repo from `$PSScriptRoot`.
- **No comments for self-evident code** — only comment where the logic is genuinely non-obvious.
- **Breathing room** — keep code visually scannable. Two blank lines between top-level function definitions. One blank line between logical groups inside a function body (e.g. before a `foreach`, before a final `return`, between a setup block and the work that uses it). A wall of code without spacing makes review and edits harder; don't be stingy with vertical whitespace.
- **Extract repeated branches into private helpers** — if the same `if ($IsWindows -or ...)` / `elseif ($IsMacOS -or $IsLinux)` (or any other repeating decision) appears in two or more functions, lift it into a small private helper (e.g. `Get-AzDevOpsPlatform` returning `'Windows'`/`'Posix'`, or `Get-AzDevOpsCronLine` building the cron string). Private helpers can use unapproved verbs since they aren't user-facing — readability of the public surface is what matters. Apply this proactively when implementing parallel `Register-/Unregister-` style pairs.
- **Never `return` a function call directly** — capture the call's result in a named local variable on its own line, then `return $thatVariable`. **Bad:** `return Get-Something -Param $x` / `return Read-AzDevOpsJsonCache -Path $p ...`. **Good:**
  ```powershell
  $result = Get-Something -Param $x
  return $result
  ```
  Reasons: a named local makes the value inspectable in a debugger / `Set-PSBreakpoint`, surfaces the type at the assignment site, gives a single explicit exit point, and makes refactoring (logging, transforming, validating before return) a one-line edit instead of restructuring the return statement. Applies to pipeline expressions too — assign `$rows = $raw | ForEach-Object { … }` then `return $rows`. Allowed exceptions: trivial value literals (`return $null`, `return $true`, `return ''`), and explicit `return` of an already-named variable.
- **Multi-line `if`/`elseif`/`else` blocks always — no inline shorthand** — every branch body lives on its own line with the body indented; never collapse a conditional to `if ($cond) { x } else { y }` on a single line. The `} else {` / `} elseif (...) {` joiners stay on the same line (existing project K&R style). Applies even when the conditional is the right-hand side of an assignment or a hashtable property value. **Bad:**
  ```powershell
  $key  = if ($null -ne $item.Parent) { $item.Parent } else { 0 }
  Id    = if ($f.'System.Id') { [int]$f.'System.Id' } else { [int]$Raw.id }
  ```
  **Good:**
  ```powershell
  $key = if ($null -ne $item.Parent) {
      $item.Parent
  } else {
      0
  }

  Id = if ($f.'System.Id') {
      [int]$f.'System.Id'
  } else {
      [int]$Raw.id
  }
  ```
  Reasons: each branch gets its own breakpoint line, adding a second statement to one branch is a one-line diff instead of restructuring, and the visual weight of the conditional matches its semantic weight.
- **Name your magic strings, codepoints, and literal values** — never inline `[char]0x1F4E6`, raw escape sequences, or string literals whose intent isn't obvious at the call site. Hoist them into named locals (or `$script:`-scoped constants when reused across functions) whose names describe purpose. **Bad:**
  ```powershell
  switch ($Type) {
      'Epic'       { return "$([char]0x1F4E6)" }
      'Feature'    { return "$([char]0x1F3AF)" }
      'User Story' { return "$([char]0x1F4DD)" }
  }
  ```
  **Good:**
  ```powershell
  $iconEpic    = "$([char]0x1F4E6)"   # package
  $iconFeature = "$([char]0x1F3AF)"   # bullseye
  $iconStory   = "$([char]0x1F4DD)"   # memo

  switch ($Type) {
      'Epic' {
          return $iconEpic
      }
      ...
  }
  ```
  Reasons: a `0x1F4E6` literal tells the reader nothing; `$iconEpic` tells them everything. The named local is also the single point of change if the glyph needs swapping. The em-dash `[char]0x2014` and the four-space tree indent `'    '` are likewise candidates for naming when they appear in two or more places.
- **Switch branches expand across multiple lines, with breathing room between them** — no `'Epic' { return $x }` one-liners. Each `case` opens on its own line, the body is indented on the next line, the closing `}` lives on its own line, and a blank line separates branches. Same rationale as the multi-line `if`/`else` rule: per-branch breakpoints, one-line diff to add a second statement, and visual weight that matches the branch's semantic weight. **Bad:**
  ```powershell
  switch ($Type) {
      'Epic'    { return $iconEpic }
      'Feature' { return $iconFeature }
      default   { return '*' }
  }
  ```
  **Good:**
  ```powershell
  switch ($Type) {
      'Epic' {
          return $iconEpic
      }

      'Feature' {
          return $iconFeature
      }

      default {
          return $iconUnknown
      }
  }
  ```

## Project Structure

```
.
├── azure_powcuts_home.ps1              # Entry point: loads powcuts_by_cli/ in order, then runs the startup hooks
├── setup.ps1                           # `pwsh ./setup.ps1` — loads the suite and runs az-Initialize-AzurePowcuts
├── README.md                           # End-user setup and usage guide
├── CLAUDE.md                           # This file
├── powcuts_by_cli/
│   ├── pow_common.ps1                  # Shared helpers: spinner, WPF building blocks, platform checks (loaded first)
│   ├── pow_timer.ps1                   # Pomodoro timer, debrief, and integrations
│   ├── azdevops_db.ps1                 # Data-plane wrappers; az calls go through Invoke-AzDevOpsAzJson, opt-in REST calls through Invoke-AzDevOpsRestJson
│   ├── azdevops_auth.ps1               # Setup, diagnostics, az-Connect-AzDevOps
│   ├── azdevops_paths.ps1              # Filesystem layout and WIQL / template defaults
│   ├── azdevops_sync.ps1               # Cache sync and silent on-open refresh
│   ├── azdevops_views.ps1              # Assigned, mentions, tree, board, and features views
│   ├── azdevops_workitems.ps1          # Startup activity digest
│   ├── azdevops_find.ps1               # Drill-down and fuzzy search
│   ├── azdevops_classification.ps1     # Areas and iterations
│   ├── azdevops_create_pickers.ps1     # Field prompts and create-flow pickers
│   ├── azdevops_create.ps1             # az-New-AzDevOps* creators
│   ├── azdevops_draft.ps1              # Draft mode: build a hierarchy locally, publish once
│   ├── azdevops_team.ps1               # Team roster and @-mentions
│   ├── azdevops_unplanned.ps1          # Unplanned work sessions
│   ├── azdevops_schema.ps1             # Per-org field-schema cache
│   ├── azdevops_openers.ps1            # az-Open-* file and folder openers
│   ├── azdevops_projects.ps1           # Multi-project map and switcher
│   ├── azdevops_setup.ps1              # az-Initialize-AzurePowcuts: guided setup that writes the managed $profile block
│   ├── azdevops_help.ps1               # az-help walkthrough
│   ├── localhost_viewer.ps1            # Shared 127.0.0.1 viewer plumbing (listener, CSP headers, tile cache)
│   ├── daily_viewer.ps1                # Daily viewer backend (port 8770)
│   ├── azresources_data.ps1            # Azure / Entra fetchers and tenant-keyed cache, az-Sync-AzResources
│   ├── azresources_views.ps1           # az-Show-Az* terminal views
│   └── azresources_viewer.ps1          # az-Start-AzResourceViewer (port 8771)
├── daily-viewer/                       # Azure DevOps dashboard front end
│   ├── index.html
│   ├── styles.css
│   ├── app.js
│   ├── favicon.svg
│   └── wpf/                            # WPF prototype (reference only)
├── azure-viewer/                       # Azure Resource Viewer front end
│   ├── index.html
│   ├── styles.css
│   ├── app.js
│   └── favicon.svg
├── docs/
│   ├── azure-devops-diagrams.md        # Kept in sync by /azdevops-diagrams-check
│   ├── azure-resources-diagrams.md
│   └── refactor/azdevops-split-plan.md # Historical
├── tests/
│   ├── check_parse.ps1                 # Fails on any .ps1 syntax error
│   ├── azdevops_setup.Tests.ps1        # URL parsing and profile-block rewrite
│   ├── azdevops_rest.Tests.ps1         # REST transport core and token handling (HTTP mocked)
│   ├── azdevops_rest_reads.Tests.ps1   # REST read wrappers return the same shape as az (HTTP mocked)
│   ├── azdevops_rest_writes.Tests.ps1  # REST write wrappers send the JSON Patch az would (HTTP mocked)
│   ├── azdevops_token_mode.Tests.ps1   # Token-mode setup, auth checks, and project switch (HTTP mocked)
│   └── no_readonly_automatic_assignments.Tests.ps1
├── vscode_snippets/azure-cli.code-snippets
└── .claude/commands/                   # Slash commands
```

## Front-End Conventions (`daily-viewer/`, `azure-viewer/`)

`daily-viewer/` and `azure-viewer/` are the browser-facing surfaces in this repo: HTML dashboards that render from a **local cache** — the Azure DevOps daily agenda, and your Azure / Entra footprint (role assignments, groups, app registrations, managed identities) respectively — served on `127.0.0.1` by a PowerShell backend built on the shared `localhost_viewer.ps1` plumbing (`daily_viewer.ps1`, `azresources_viewer.ps1`). Both are **operated, not read** — treat it as information design, and hold it to the rules below. `/senior-frontend-engineer` (part of `/code-review`) enforces them.

The shell rules elsewhere in this file still apply in spirit — **match the surrounding style**, **breathing room**, **name your magic values**, **no self-evident comments**, **no premature abstraction**. These add to them for HTML/CSS/JS.

### Security — the browser is untrusted (NO EXCEPTIONS)

- **Escape untrusted data — never build markup from it.** Azure DevOps titles, discussion text, display names, and area/iteration paths are user-entered; so are Entra group / app / identity display names, role names, and ARM scope paths in `azure-viewer/`. Inject them with `textContent` / `createElement` / `setAttribute`, or a templater that escapes by default. **Never** `innerHTML = "…" + item.title` or `innerHTML` a template string with interpolated cached fields — that is the XSS hole this project is most likely to grow. Static literal markup (no interpolation) is fine.
- **Secrets stay server-side.** No Azure DevOps PAT, `az` token, connection string, or org secret in HTML/JS/config shipped to the page. The token lives in the backend process only.
- **Bind the local server to `127.0.0.1`/`localhost` only** — never `0.0.0.0`. The browser talks to a same-origin local endpoint; the endpoint holds the credentials.

### Structure & accessibility

- **Semantic first.** Collapsibles are `<details>/<summary>` (native keyboard + `aria-expanded`, works with JS off), not `<div onclick>`. Interactive things are `<button>`. Wrap the page in `<main>` and each tile in a `<section aria-labelledby>`; the toolbar is a `<header>`/`<nav>`. Repeated item rows are `<ul><li>`, not sibling `<div>`s. Meeting times are `<time datetime="…">`.
- **Label the non-text.** Icon-only buttons get `aria-label`; decorative SVGs get `aria-hidden="true"`.
- **Announce async change.** A refresh that flips "cached 5m ago" → "cached just now" updates an `aria-live="polite"` region so it isn't silent to a screen reader.
- **Focus & motion.** Every interactive element has a visible `:focus-visible` state; all animation sits under `@media (prefers-reduced-motion: reduce)`.

### CSS

- **Design tokens via custom properties.** Colors, spacing, and type sizes go through `var(--…)`. Keep a spacing scale (`--space-1…`) — don't scatter ad-hoc `px` paddings.
- **Theme by redefining tokens only.** Light/dark live in `:root`, `@media (prefers-color-scheme: dark)`, and `:root[data-theme="dark"|"light"]`, and they redefine **only the tokens**. A component that hardcodes a color inside a theme block breaks the other theme. Style both themes with equal care.
- **`rem` for type and spacing** (scales with the user's font-size); `px` only for borders/hairlines.
- **Low specificity.** Single classes or `data-*` attributes. No `#id` selectors for styling, no `!important`, no long descendant chains.

### Structure of the code (MVC / separation of concerns)

- **The view is a function of data.** Render tiles from a JS data model (a render function or `<template>` + `.map()`), not hand-authored per-item markup. A count/badge is derived (`items.length`), never a second literal that can drift from the list it summarizes.
- **Model / View / Controller stay separate.** Model = the cached JSON (+ staleness rules); View = the render layer; Controller = event handlers + the thin local API. Keep the **cheap cache-read** path distinct from the **expensive per-tile refresh** (the `az`/Outlook call) — that split is the whole point of the cache.
- **CSP-friendly in the served app.** No inline `onclick=`/`style=` (use `addEventListener`), no CDN scripts or webfont links — self-contained / same-origin so the page runs under a strict CSP with no `unsafe-inline`. **Exception:** the single-file mock (`index.html`) and any Artifact preview keep inline `<style>`/`<script>` — that's required by the Artifact CSP and is the established pattern for the mock phase.
- **Vanilla JS, no framework.** At this scale (a handful of tiles) a render function plus one small state object beats React/Vue and keeps the "opens instantly, no build step" property. Don't add a framework, client router, or state store unless an issue explicitly calls for it — that's premature abstraction.
- **Progressive enhancement.** Core content and collapse degrade gracefully (the `<details>` tiles already work with JS disabled — don't replace them with a JS-only toggle).

### Externalize when it goes live

The mock is one self-contained `index.html` (fine, and required for Artifact preview). When it becomes a served app, split linked `styles.css` + `app.js` (browser caching, strict CSP, separately testable render functions). Backend `.ps1` serving either viewer (`daily_viewer.ps1`, `azresources_viewer.ps1`, `localhost_viewer.ps1`, and anything under `daily-viewer/`) follows the PowerShell rules above and is reviewed by both `/senior-powershell-engineer` and `/senior-frontend-engineer`.

## Architecture Patterns

### Load Flow

```
User opens a PowerShell terminal
  → $profile dot-sources azure_powcuts_home.ps1
    → each file in powcuts_by_cli/ is dot-sourced, in list order
      → Start-AzDevOpsBackgroundSync refreshes a stale cache in a hidden pwsh
      → Invoke-AzDevOpsStartupDigest prints cached activity
```

### Key Design Decisions

- **Cache first.** Views and dashboards read local JSON. Only sync and refresh commands call `az`.
- **Azure Resource Viewer is read-only.** It never changes anything in Azure or Entra.
- **bashcuts is optional.** Two connections exist, both guarded with `Get-Command`:
  - `azdevops_views.ps1` calls `Register-OutlookDaySection` at load time, so bashcuts must load first.
  - `daily_viewer.ps1` calls `ol-Get-OutlookAgenda` when it builds the calendar.

## Implementation Checklist

- [ ] Read the target files first and match their style
- [ ] Add new files to `azure_powcuts_home.ps1`
- [ ] Run the parse and Pester checks
- [ ] Update the README for new commands, settings, or setup steps
- [ ] Add new public Azure DevOps commands to the `az-help` catalog in `azdevops_help.ps1`
- [ ] Update `docs/azure-devops-diagrams.md` when Azure DevOps functions change
- [ ] Give the user a verification plan

## Slash Commands (`.claude/commands/`)

| Command | What it does |
|---|---|
| `/new-issue` | Scopes an idea with you, then drafts and creates a GitHub issue |
| `/next-task <N>` | Picks up an issue, creates a branch, and plans the work |
| `/project-sync` | Aligns issue, PR, and branch |
| `/criteria-check` | Checks acceptance criteria against the code |
| `/docs-check` | Audits README, CLAUDE.md, and entry-point wiring |
| `/azdevops-diagrams-check` | Keeps `docs/azure-devops-diagrams.md` in sync with the source |
| `/code-review` | Runs the five reviewers below plus `/security-review` in parallel |
| `/senior-powershell-engineer` | PowerShell review |
| `/senior-clean-code-engineer` | Duplication, function shape, and abstraction review |
| `/senior-frontend-engineer` | Review of `daily-viewer/` and `azure-viewer/` |
| `/senior-azure-resources-engineer` | ARM, RBAC, and `az` usage review |
| `/senior-entra-identity-engineer` | Entra ID, Graph, and credential review |
| `/pr-body` | Builds the PR body table of contents |
| `/pr-diagram` | Adds a diagram of new functions to the PR body |
| `/pr-flow` | Full pipeline from checks to a reviewed PR |
