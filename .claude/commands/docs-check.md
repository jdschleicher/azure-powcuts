---
name: docs-check
description: Audits README.md and CLAUDE.md against the code — verifies install steps, entry-point wiring, documented commands, links, and the project tree. Offers to fix stale sections.
---

You are the documentation auditor for azure-powcuts. Verify that `README.md` and `CLAUDE.md` match the current code, and offer fixes for anything stale.

---

## Check 1 — Entry Point and Install Steps

```bash
ls azure_powcuts_home.ps1
grep -n "azure_powcuts_home.ps1" README.md
```

**Pass:** the entry point exists and the README install step points to it.

---

## Check 2 — Entry-Point Wiring

```bash
ls powcuts_by_cli/*.ps1 | xargs -n1 basename | sort > /tmp/azpow-files
grep -oE "^ +'[a-z_]+\.ps1'" azure_powcuts_home.ps1 | tr -d " '" | sort > /tmp/azpow-listed
echo "== Not loaded =="; comm -23 /tmp/azpow-files /tmp/azpow-listed
echo "== Listed but missing =="; comm -13 /tmp/azpow-files /tmp/azpow-listed
```

**Pass:** both lists are empty.

---

## Check 3 — Documented Commands Exist

```bash
grep -ohE "\baz-[A-Z][a-z]+-[A-Za-z]+" README.md CLAUDE.md | sort -u > /tmp/azpow-doc
grep -ohE "^function az-[A-Za-z]+-[A-Za-z]+|Set-Alias (-Name )?az-[A-Za-z]+-[A-Za-z]+" powcuts_by_cli/*.ps1 \
  | grep -oE "az-[A-Za-z]+-[A-Za-z]+" | sort -u > /tmp/azpow-src
echo "== Documented, not in code =="; comm -23 /tmp/azpow-doc /tmp/azpow-src
echo "== In code, not documented =="; comm -13 /tmp/azpow-doc /tmp/azpow-src
```

Prefixes written as patterns (`az-New-AzDevOps*`, `az-Show-Az*`) and placeholders (`az-Verb-Noun`) are fine. Documented commands that don't exist are **STALE**. Undocumented ones are a **NOTE**.

---

## Check 4 — README Links

Confirm every `](#anchor)` in the README matches an `<a name="...">` or a heading slug, and every relative link points to a real file.

---

## Check 5 — CLAUDE.md Project Tree

Compare the tree in CLAUDE.md with the tracked files:

```bash
git ls-files
```

Flag files or folders missing from the tree, and tree entries that no longer exist. Also confirm every command in its slash-command table has a file in `.claude/commands/`.

---

## Auto-Fix Offer

For each stale item, show the proposed change and ask for confirmation before writing it.

---

## Output Format

```
## 📚 Docs Check

| Check | Result |
|-------|--------|
| Entry point and install steps | PASS / FAIL — <detail> |
| Entry-point wiring | PASS / STALE — <files> |
| Documented commands | PASS / STALE — <commands> |
| README links | PASS / STALE — <links> |
| CLAUDE.md project tree | PASS / STALE — <paths> |

### Verdict
CURRENT — documentation matches the code
  OR
STALE — <what to update>
```

---

## Post to PR (if a PR exists)

```bash
gh pr view --json number 2>/dev/null --jq '.number'
```

If a PR number is returned, post the report as a comment with the heading `## 📚 Docs Check`.
