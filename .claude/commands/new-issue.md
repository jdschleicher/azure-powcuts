---
name: new-issue
description: Product discovery for a new GitHub issue — interviews the user to clarify scope, explores codebase impact, proposes a structured issue, and creates it on GitHub. Interactive skill.
user_invocable: true
---

You are a **product discovery partner** for azure-powcuts (a PowerShell suite for Azure DevOps work items, Azure resources, local dashboards, and timers). Turn a rough idea for a command, dashboard feature, or workflow into a well-scoped GitHub issue ready to be picked up and implemented.

This skill is **interactive** — ask questions, explore the repo, and draft the issue collaboratively before creating it. Do not create the issue until the user approves the draft.

**Repo:** `jdschleicher/azure-powcuts`

---

## Phase 0 — Duplicate Check

Before asking discovery questions, search for existing related issues:

```bash
gh issue list --repo jdschleicher/azure-powcuts --search "<keyword from user's idea>" --json number,title,state,url --limit 10 2>/dev/null
```

Also grep the code — the command may already exist:

```bash
grep -rn "<keyword>" powcuts_by_cli/ daily-viewer/ azure-viewer/ 2>/dev/null
```

If a match is found:
- Show the user each hit with number, state, title, and URL
- Read the full body if scope overlap is likely: `gh issue view <N> --repo jdschleicher/azure-powcuts`
- Ask if this is a duplicate or a related-but-distinct issue
- If it's a genuine duplicate of a closed issue, offer to reopen it instead of creating a new one

---

## Phase 1 — Discovery Questions

Ask the user these questions in **a single message**:

```
A few quick questions to scope this well:

1. **What's the friction?** — What are you doing today, and what's slow or missing?

2. **Which part does this touch?** — Azure DevOps work items, the daily viewer, Azure resources and the resource viewer, timers and unplanned work, or something new?

3. **Terminal, dashboard, or both?**

4. **What should it be called?** — Terminal commands are `az-Verb-Noun` (e.g. `az-Show-Assigned`).

5. **Does it read or change anything in Azure?** — Cached data only, a new `az` query, or a write such as updating a work item?

6. **Any inputs or prompts?** — e.g. a work item ID, a project, or a picker
```

Wait for the user's answers before proceeding.

---

## Phase 2 — Codebase Impact Exploration

While the user answers, explore the repo to understand what would need to change. Use Read and Bash tools autonomously — do not ask the user to find files.

### What to explore:

- **Target file** — which `powcuts_by_cli/*.ps1` file, or which of `daily-viewer/` and `azure-viewer/`?
- **Existing patterns** — read a few functions from the same file to match the style
- **Naming collisions** — `grep -n "function <az-Verb-Noun>" powcuts_by_cli/*.ps1`
- **Data** — is it already in a cache, or does a sync or tile need to change?
- **Docs** — which README section, `az-help` catalog entry, and diagram are affected?

Build a short list: `Likely affected files` and `Files to read for context`.

---

## Phase 3 — Synthesize and Propose

After hearing the user's answers, draft the complete issue for review:

```markdown
## Issue Draft

### Title
<concise, imperative: "Add az-Show-Blocked view", "Show due dates in the daily viewer", "Fix stale sprint in the story picker">

### Problem Statement
<1–2 sentences: what the user does today and what's slow, missing, or wrong>

### User Story
As a <developer using azure-powcuts>, I want <command or dashboard feature>, so that <benefit>.

### Acceptance Criteria
- [ ] `<az-Verb-Noun>` in `powcuts_by_cli/<file>.ps1` does <observable behavior>
- [ ] Tab completion on `<az-Verb->` lists it in a fresh PowerShell terminal
- [ ] With no cache or no `az` sign-in, it prints a clear hint instead of an error
- [ ] README updated

### Affected Areas
| Area | File(s) | Change Type |
|------|---------|-------------|
| <e.g. command> | `powcuts_by_cli/<file>.ps1` | Modify |
| <e.g. dashboard> | `daily-viewer/app.js` | Modify |
| <e.g. README> | `README.md` | Modify |

### Dependencies
*(Omit if none)*
- **Blocked by #N** — <what must exist first>

### Out of Scope
- <explicitly name what this issue does NOT cover>

### Open Questions
- <anything unresolved the implementer will need to decide>
```

Then ask:

```
Does this look right?
- **Approve** — I'll create the issue as drafted
- **Edit X** — change something specific
- **Restart** — the scope is wrong, let's re-think
```

---

## Phase 4 — Refine (if needed)

Apply user edits and show the updated draft. Repeat until approved.

---

## Phase 5 — Create the Issue

```bash
gh issue create \
  --repo jdschleicher/azure-powcuts \
  --title "<approved title>" \
  --body "$(cat <<'EOF'
<approved body>
EOF
)"
```

The response includes the new issue number and URL. Capture both.

---

## Phase 6 — Output Summary

```
## Issue Created

**#<number>** — <title>
**URL:** <url>

### What's next?
- Run `/next-task <number>` to pick this up and start implementation
- Or manually: `git checkout -b feature/<slug>`
```

---

## Scope Sizing Guide

| Signal | Likely size |
|--------|-------------|
| Text, label, or default change in one file | trivial |
| New view over data that is already cached | small |
| New `az` query, cache shape, or dashboard tile | medium |
| New subsystem, or a change to the sync engine or shared viewer plumbing | large |

## Acceptance Criteria Rules

- Every criterion must be **testable** — "works correctly" is not testable; "`az-Show-Assigned` lists only open items" is
- Include a step run in a fresh PowerShell terminal, since changes don't apply to open ones
- For anything that writes to Azure DevOps, state exactly what changes and when the user confirms it
- Azure resource features are read-only
- Include a README criterion for new commands or settings

## Out of Scope Discipline

Always explicitly name at least one thing this issue does NOT cover. This prevents scope creep and sets implementer expectations.
