---
name: pr-flow
description: Full PR pipeline for azure-powcuts — syntax checks, commit, push, create PR, sextet code review (PowerShell + security + clean-code + front-end + Azure resources + Entra ID), criteria check, docs check, pr-body ToC, per-PR mermaid diagram. One command to ship.
---

You are the full PR pipeline orchestrator for azure-powcuts (a PowerShell suite for Azure DevOps and Azure resources). Run every check in the correct order, gate on failures, and produce a fully reviewed, documented PR.

**Repo:** `jdschleicher/azure-powcuts`

## Overview

1. **Phase 1** — Pre-commit checks (PowerShell parse, Pester, entry-point wiring, leftovers)
2. **Phase 2** — Commit, push, create PR
3. **Phase 3** — Sextet code review (`/code-review` — PowerShell + security + clean-code + front-end + Azure resources + Entra ID in parallel)
4. **Phase 4** — Docs check (`/docs-check`)
5. **Phase 5** — Criteria check (`/criteria-check`)
6. **Phase 5b** — AzDO diagrams check (`/azdevops-diagrams-check`) — runs only when Azure DevOps source files changed
7. **Phase 6** — PR body ToC (`/pr-body`)
8. **Phase 7** — PR mermaid diagram (`/pr-diagram`) — per-PR flow drawn into the body below the ToC

Each phase gates on the previous. If Phase 1 fails, stop.

---

## Phase 1 — Pre-Commit Checks

Run these checks inline with Bash tools. Do NOT invoke `/docs-check` or other skills here — execute each check directly.

**1a. Identify changed files:**
```bash
git diff --name-only main...HEAD 2>/dev/null
git status --short
```

**1b. PowerShell parse (only if pwsh is on PATH):**
```bash
if command -v pwsh >/dev/null 2>&1; then
  pwsh -NoProfile -File tests/check_parse.ps1
else
  echo "SKIPPED — pwsh not on PATH"
fi
```
Pass: `OK`, or pwsh unavailable (skipped, not failed).

**1c. Pester (only if Pester is installed):**
```bash
pwsh -NoProfile -Command 'if (Get-Module -ListAvailable Pester) { Invoke-Pester ./tests -CI } else { "SKIPPED — Pester not installed" }'
```
Pass: zero failed tests, or skipped.

**1d. Entry-point wiring — every file must be loaded:**
```bash
for f in powcuts_by_cli/*.ps1; do
  grep -q "'$(basename "$f")'" azure_powcuts_home.ps1 || echo "ORPHAN: $f (not listed in azure_powcuts_home.ps1)"
done
```
Pass: zero ORPHAN entries.

**1e. Debug / leftover artifacts:**
```bash
git diff main -- '*.ps1' '*.js' '*.html' '*.css' \
  | grep -E "^\+" \
  | grep -E "TODO|FIXME|XXX|console\.log|Write-Debug|debugger" || true
```
Pass: zero matches (or only intentional ones the user accepts).

**Gate:** If 1b, 1c, or 1d fails, stop. Tell the user what failed. Do not proceed to Phase 2.

---

## Phase 2 — Commit, Push, and PR

```bash
git status
git branch --show-current
```

**2a. Commit (if uncommitted changes):**
Stage changed files by name (not `git add .`). Ask the user for a commit message or draft one. Commit.

**2b. Push:**
```bash
git push -u origin $(git branch --show-current)
```

**2c. Create PR (if none exists):**
```bash
gh pr view --repo jdschleicher/azure-powcuts --json number,url 2>/dev/null
```
If no PR:
1. Extract issue number from branch name if present
2. Look up issue title: `gh issue view <N> --repo jdschleicher/azure-powcuts --json title`
3. Create PR:
   ```bash
   gh pr create \
     --repo jdschleicher/azure-powcuts \
     --title "<title>" \
     --body "$(cat <<'EOF'
   ## Summary
   <brief description>

   ## Issue
   Closes #<N>

   ## Changes
   <list changed files / new functions>

   ## Test Plan
   - [ ] Open a fresh PowerShell terminal — the suite loads with no errors
   - [ ] Run `<az-Verb-Noun>` and confirm the expected behavior
   EOF
   )"
   ```

If a PR already exists, note its number and URL and continue.

---

## Phase 3 — Sextet Code Review

Invoke `/code-review`. This launches six reviewers in parallel:
- 💠 Senior PowerShell Engineer
- 🛡️ Senior Security Engineer (`/security-review`)
- 🧼 Senior Clean-Code Engineer (`/senior-clean-code-engineer`) — duplication, function shape, abstraction debt; enforces CLAUDE.md's extract-repeated-branches + breathing-room rules
- 🎨 Senior Front-End Engineer (`/senior-frontend-engineer`) — the `daily-viewer/` / `azure-viewer/` web surface
- ☁️ Senior Azure Resources Engineer (`/senior-azure-resources-engineer`) — ARM / RBAC correctness, `az` invocation shape, fan-out cost, read-only guarantee
- 🔐 Senior Entra ID Engineer (`/senior-entra-identity-engineer`) — token + secret exposure, sign-in coverage, Graph correctness, app reg vs SP semantics

Each posts its own comment to the PR. Wait for all six to complete.

**Gate:** If any reviewer returns `REQUEST CHANGES` on a CRITICAL finding, surface it to the user and ask whether to proceed or fix first. HIGH/MEDIUM findings are non-blocking but should be summarized. Clean-code HIGH findings (named CLAUDE.md violations like duplicated branches across 2+ functions) are blocking — fix before merging. Azure Resources / Entra ID CRITICAL findings (a mutating `az` verb in read-only code, a token or secret reaching a cache / log / response) are always blocking.

---

## Phase 4 — Docs Check

Invoke `/docs-check` as an Agent. Wait for completion.

**Gate:** If `STALE` findings exist (e.g. a file missing from the entry point, or an entry for a deleted file), surface them and ask whether to proceed or fix first. Cosmetic README drift is non-blocking; orphaned files in `powcuts_by_cli/` are blocking (users won't get the new command).

---

## Phase 5 — Criteria Check

Invoke `/criteria-check`. Wait for completion.

If no Acceptance Criteria section exists in the linked issue, note it and continue.

---

## Phase 5b — Azure DevOps Diagrams Check

Invoke `/azdevops-diagrams-check`. The skill self-gates: if no Azure DevOps source files changed in this branch (none of `powcuts_by_cli/azdevops_*.ps1` or any other file containing `az boards|devops|repos|pipelines`), it exits with `N/A` and Phase 5b is a no-op.

When triggered, the skill compares `docs/azure-devops-diagrams.md` against the current source — function inventory, `az` subcommand coverage — and proposes concrete mermaid edits for each gap. Edits apply on user confirmation.

**Gate:** STALE without applied fixes is **blocking** (the diagram doc misleads readers if it lags the code). DRIFT-only findings (already-edited diagrams that still don't fully match source) are non-blocking but must be summarized so the user can decide.

---

## Phase 6 — PR Body ToC

Invoke `/pr-body` to aggregate all skill report verdicts and update the PR body navigation hub.

---

## Phase 7 — PR Mermaid Diagram

Invoke `/pr-diagram` to render a per-PR flow diagram (mermaid `flowchart TD`) of the new public functions and their hand-offs, and embed it in the PR body between idempotent markers. The diagram lands just below the ToC and just above `## Summary`, so a reviewer landing on the PR sees one picture of the delta before the prose.

**Not gated** — diagram-generation failure is informational, not blocking. If the skill reports `no public functions added`, skip without complaint (e.g. doc-only or refactor-only PRs).

---

## Final Summary

```
## PR Flow Complete — PR #<number>

### Phase Results
| Phase | Result |
|-------|--------|
| PowerShell Parse | ✅ PASS / ⏭️ SKIPPED |
| Pester | ✅ PASS / ⏭️ SKIPPED |
| Entry-Point Wiring | ✅ WIRED |
| Debug Artifacts | ✅ CLEAN |
| 💠 PowerShell Engineer Review | ✅ APPROVE / ❌ REQUEST CHANGES |
| 🛡️ Security Audit | ✅ PASS / ❌ FAIL |
| 🧼 Clean-Code Engineer Review | ✅ APPROVE / ❌ REQUEST CHANGES |
| 🎨 Front-End Engineer Review | ✅ APPROVE / ❌ REQUEST CHANGES |
| ☁️ Azure Resources Engineer Review | ✅ APPROVE / ❌ REQUEST CHANGES |
| 🔐 Entra ID Engineer Review | ✅ APPROVE / ❌ REQUEST CHANGES |
| Docs Check | ✅ CURRENT / ⚠️ <stale items> |
| Criteria Check | ✅ PASS / ⏭️ no AC section |
| AzDO Diagrams Check | ✅ CURRENT / ⏭️ N/A / ⚠️ <stale sections> |
| PR Body | ✅ Updated |
| PR Diagram | ✅ Rendered / ⏭️ no public functions added |

### PR
**#<number>** — <title>
**URL:** <url>

### Verdict
✅ READY TO MERGE
  OR
⚠️ NEEDS ATTENTION — <list blocking issues>
```
