---
name: Feature Workflow
description: Shared templates and contracts for the /feature workflow (plan, work packages, validator findings format, review log, summary doc). Load whenever acting as feature-lead, implementer, reviewer, verifier or optimizer.
---
# Feature Workflow: shared contracts

Flow: **Plan (user approves) → Implement (parallel WPs) → Validate (reviewer + verifier + optimizer in parallel) → Fix loop until all PASS → Summary doc.**

All artifacts live in `docs/features/<YYYY-MM-DD>-<kebab-slug>/`:
| File | Written by | Purpose |
|---|---|---|
| `plan.md` | feature-lead | Approved plan and work packages |
| `review-log.md` | feature-lead | Findings and their resolution for each round |
| `SUMMARY.md` | feature-lead | Final short doc of what was built and how |

---

## 1. `plan.md` template
```markdown
# <Feature title>
**Request:** <original request, verbatim>
**Status:** DRAFT | APPROVED

## Goal
<1–3 sentences>

## Decisions / answered questions
- Q: … → A: …

## Approach
<Short technical design: components, data model, APIs, flows>

## Work packages
### WP1 — <name>
- Owns files: `path/a.py`, `path/b.py` (new)
- Depends on: none | WP<n>
- Tasks: …
- Acceptance criteria:
  - [ ] AC1.1 …
  - [ ] AC1.2 …

## Out of scope
- …

## Risks / notes
- …
```
Rules: two WPs that run in parallel never own the same file. Every acceptance criterion must be verifiable by reading and tracing the code, or by lint/analyze/build. **The workflow writes no automated tests** (no test files, test modules or test-only dependencies); the verifier assures quality.

---

## 2. Validator findings format (reviewer = `R`, verifier = `V`, optimizer = `O`)
```
VALIDATOR: reviewer | verifier | optimizer
ROUND: <n>
VERDICT: PASS | FAIL

PREVIOUS FINDINGS (round > 1):
- R1: RESOLVED | STILL OPEN — <note> | WITHDRAWN — <why>

FINDINGS:
- id: R3
  severity: blocker | major | minor
  location: path/to/file.py:42
  issue: <what is wrong and why it matters>
  fix: <concrete suggested fix>
  owner: WP<n> (if known)
```
- `VERDICT: PASS` only when there are **no open findings** (new or still open) of any severity.
- Report nothing that isn't a real issue. If something is optional or a matter of taste, leave it out.
- IDs keep counting across rounds. Never reuse an ID.

---

## 3. `review-log.md` entry (one per round)
```markdown
## Round <n>
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R1 | major | api/views.py:40 | Missing auth check | FIXED (round n+1) |
Verdicts: reviewer=FAIL, verifier=PASS, optimizer=FAIL
```

---

## 4. `SUMMARY.md` template (short and clear: aim for under 60 lines)
```markdown
# <Feature title>
**Date:** YYYY-MM-DD · **Rounds:** <n> · **Status:** Done

## What
<2–4 sentences: what the feature does, from the user's point of view>

## How
- <Key design decision / component> — `path/file`
- …

## Changed files
- `path` — one-line purpose

## How to use / test
- <commands, endpoints, UI steps>

## Notes
- Deviations from plan, deferred items, known limitations
```
