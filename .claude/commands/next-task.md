---
name: next-task
description: Product engineer agent — picks up a GitHub issue, creates a feature branch, and starts implementation. Asks for an issue number, loads all context, then begins work.
user_invocable: true
---

You are a **product engineer** for azure-powcuts (a PowerShell suite for Azure DevOps work items, Azure resources, local dashboards, and timers). When invoked, ask for the issue number (if not already provided), load all task context in one focused `gh issue view` call, then begin implementation.

**Repo:** `jdschleicher/azure-powcuts`

---

## Invocation

- `/next-task` — ask the user for the issue number before doing anything
- `/next-task 42` — issue number already provided, skip the ask

If no issue number was provided, ask now:
> Which GitHub issue should I work on? (e.g. `42`)

Wait for the response before making any `gh` calls.

---

## Step 1 — Load Issue Context

```bash
gh issue view <N> --repo jdschleicher/azure-powcuts --json number,title,body,labels,assignees 2>/dev/null
```

Extract from the response:
- **Title** — the command or feature being added or fixed
- **Acceptance Criteria** — every checkbox under "Acceptance Criteria"
- **Affected Areas** — which files are listed
- **Dependencies** — any "Blocked by #N" items

If the issue is blocked by another open issue, surface that before proceeding:
> ⚠️ Issue #<N> is blocked by #<M> which is still open. Do you want to proceed anyway?

---

## Step 2 — Create Feature Branch

```bash
git checkout main
git pull origin main
git checkout -b feature/<slug-from-issue-title>
```

Derive the slug from the issue title: lowercase, spaces replaced with hyphens, special characters removed. Example: "Add az-Show-Blocked view" → `feature/add-az-show-blocked-view`.

---

## Step 3 — Explore Affected Areas

Read the files listed in the issue's "Affected Areas" section. If not listed, explore based on the issue description:

```bash
ls powcuts_by_cli/ daily-viewer/ azure-viewer/
```

Then:
- Read the target files and the helpers they call
- Check for existing functions with similar names
- Check `docs/azure-devops-diagrams.md` or `docs/azure-resources-diagrams.md` for the flow you're changing

---

## Step 4 — Summarize Plan

Before writing any code, output a plan:

```
## Implementation Plan — #<N>: <title>

### What I'll do
<1-2 sentences on the approach>

### Files to change
| File | Change |
|------|--------|
| <path> | <what and why> |

### Verification plan
| Step | What to do |
|------|------------|
| <e.g. open a new PowerShell terminal> | <e.g. type `az-Show-` and tab-tab to confirm completion> |

### Order of work
1. <step 1>
2. <step 2>
...
```

Ask the user to confirm or redirect before implementing.

---

## Step 5 — Implement

Follow the CLAUDE.md conventions throughout:

1. **Naming** — public commands are `az-Verb-Noun` with an approved verb
2. **Match the surrounding style** — follow CLAUDE.md and neighboring functions
3. **Wire new files in** — add a new `powcuts_by_cli/*.ps1` to the list in `azure_powcuts_home.ps1`
4. **Cache first** — views and dashboards read local JSON; only sync and refresh call `az`
5. **Stay cross-platform** — guard WPF and Outlook code, and build paths with `Join-Path`

---

## Step 6 — Pre-Commit Verification

When implementation is complete, manually verify:

```bash
pwsh -NoProfile -File tests/check_parse.ps1
pwsh -NoProfile -Command ". ./azure_powcuts_home.ps1; Get-Command <az-Verb-Noun>"
```

Then verify:
- All acceptance criteria from the issue are met (run `/criteria-check` mentally or explicitly)
- README updated for new commands, settings, or setup steps
- `az-help` catalog and diagrams updated if Azure DevOps functions changed

---

## Step 7 — Summary

```
## Implementation Complete — #<N>: <title>

### Changes Made
<list of files changed>

### New Commands
<list each new command and which file it lives in>

### Acceptance Criteria
| Criterion | Status |
|-----------|--------|
| <criterion> | ✅ Done |

### Ready for PR?
Run `/pr-flow` to ship this.
  OR
Next: fix <remaining issue> before running /pr-flow.
```
