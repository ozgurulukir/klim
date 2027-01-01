---
title: Use Cases
description: Practical workflows for nightly audits, multi-agent chains, isolated worktree fixes, and Web UI drafting.
category: Guides
order: 2
lang: en
kind: doc
source_doc: docs/use-cases.md
---
# Use cases

This guide shows five practical workflows with Klim: recurring read-only audits, multi-agent second opinions, isolated worktree fixes, mixed review-fix-verify chains, and interactive drafting in the local Web UI.

## 1. Nightly read-only audits across multiple repositories

Use `read_only` mode (the default) when you want scheduled reports without any file changes in your repositories.

1. Author your own reusable prompts with `klim prompts create` (or pass `--prompt "..."` directly), then create one job per repository:

```bash
klim prompts create \
  --id security-check \
  --title "Security & Dependencies" \
  --content "Perform a read-only security and dependency review of this repository and output prioritized Markdown findings."

klim prompts create \
  --id docs-sync \
  --title "Docs Sync Check" \
  --content "Compare README and docs/ against the source code (read-only) and report any drift."

klim jobs create \
  --id api-security-audit \
  --name "API Security Audit" \
  --repo /path/to/api-service \
  --agent claude \
  --prompt-id security-check \
  --cron "0 2 * * *"

klim jobs create \
  --id web-docs-sync \
  --name "Web Docs Sync" \
  --repo /path/to/web-app \
  --agent agy \
  --prompt-id docs-sync \
  --cron "30 2 * * 1"
```

2. Verify each job with a dry-run, then register your user-level OS scheduler:

```bash
klim run api-security-audit --dry-run
klim schedule preview
klim schedule install
```

3. Read the latest report from the terminal or open `klim ui`:

```bash
klim reports api-security-audit
```

## 2. Multi-agent second opinion chain

Use a linear chain when one agent should inspect the repository and a second agent should verify the findings, challenge false positives, or build an action plan.

1. Create two read-only jobs pointing to the same repository with different agents:

```bash
klim jobs create \
  --id repo-audit-step \
  --name "Primary Repo Audit" \
  --repo /path/to/project \
  --agent agy \
  --prompt "Perform a read-only repository audit and emit a klim-handoff JSON summary."

klim jobs create \
  --id second-opinion-step \
  --name "Second Opinion Review" \
  --repo /path/to/project \
  --agent opencode \
  --args "--pure" \
  --prompt "Review the previous step findings, verify each claim against the codebase, remove false positives, and rank real issues."
```

2. Link them in a chain. Use `--handoff best_effort` (default) to fall back to the previous report if the structured `klim-handoff` JSON block is missing, or `--handoff strict` to fail the step when valid JSON is missing:

```bash
klim chains create \
  --id audit-second-opinion \
  --name "Audit and Second Opinion" \
  --steps repo-audit-step,second-opinion-step \
  --handoff best_effort \
  --cron "0 3 * * 1"
```

3. Dry-run the chain, run it, and inspect the per-step handoff artifacts:

```bash
klim chains run audit-second-opinion --dry-run
klim chains run audit-second-opinion
klim chains runs audit-second-opinion
```

If step 1 emits `"continue": false` inside its `klim-handoff` JSON block (for example, when no issues are found), Klim marks remaining steps `skipped_by_handoff` and stops early.

## 3. Isolated automated fixes without touching your active branch

Use `--workspace worktree_write` when you want a coding agent to apply fixes, run tests, and commit locally without modifying your checked-out working tree or pushing to a remote.

1. Create a `worktree_write` job targeting the Git repository root. Add `--base-ref <revspec>` (for example `origin/main`, a tag, or a commit) to cut the isolated branch from a specific ref instead of `HEAD`; Klim never fetches, so remote-tracking refs are only as fresh as the last `git fetch`:

```bash
klim jobs create \
  --id lint-and-fix \
  --name "Automated Lint and Bug Fix" \
  --repo /path/to/project \
  --agent claude \
  --workspace worktree_write \
  --base-ref origin/main \
  --prompt "Inspect the repository for lint errors and small bugs, apply safe fixes, run the test suite, and summarize all changes. Do not push."
```

2. Run the job:

```bash
klim run lint-and-fix
```

3. Inspect what Klim created:
   - Your active branch and working tree remain unchanged.
   - If the agent modified files, Klim commits them locally to a new branch named `klim/lint-and-fix/<timestamp>`, removes the temporary worktree directory, and appends a `Worktree Summary` section (`git diff --stat` and branch name) to the Markdown report.
   - If no files changed, Klim deletes the empty branch automatically.

4. Review, merge, or discard the generated branch in your repository:

```bash
git diff main..klim/lint-and-fix/<timestamp>
git merge klim/lint-and-fix/<timestamp>
# Or discard it:
git branch -D klim/lint-and-fix/<timestamp>
```

## 4. Review, fix, and verify chain on the same repository

You can mix `read_only` and `worktree_write` jobs in one chain. Klim tracks the latest generated `worktree_branch` per repository across the chain, so later steps on the same repository can inspect or build on top of earlier commits even if a `read_only` step sits between them.

1. Define three jobs for the same repository:
   - `step-review` (`read_only`): identifies concrete bugs and outputs a `klim-handoff` summary.
   - `step-fix` (`worktree_write`): implements the fixes on an isolated `klim/step-fix/<ts>` branch and commits locally.
   - `step-verify` (`read_only`): reads `KLIM_PREV_WORKTREE_BRANCH` from the handoff context, inspects `git diff main..$KLIM_PREV_WORKTREE_BRANCH`, and reports whether the patch is safe to merge.

2. Chain them together:

```bash
klim chains create \
  --id review-fix-verify \
  --name "Review, Fix, and Verify" \
  --steps step-review,step-fix,step-verify \
  --handoff best_effort
```

3. Run the chain:

```bash
klim chains run review-fix-verify
```

If you add a fourth `worktree_write` step on the same repository, Klim bases its worktree on the branch created by `step-fix` rather than `HEAD`, preserving earlier commits.

### Autonomous PR lifecycle (`worktree_autonomous`)

When you explicitly want an end-to-end PR workflow (`resolve issue -> open PR -> review -> fix findings -> update PR -> merge PR`), use `--workspace worktree_autonomous` on the steps that push or manage PRs:

- Agents may edit files, commit, push to their isolated `klim/...` branch, and manage PRs via `gh`/`glab`; the prompt instructs them not to force-push or push directly to `main`/`master` (Klim does not enforce this at the Git level).
- Inside a chain on the same repository, subsequent `worktree_autonomous` steps automatically **continue on the same `klim/...` branch** created by the earlier step, so follow-up fixes push directly to the open PR's branch.
- For autonomous merges, enable GitHub Branch Protection with required CI checks and use `gh pr merge --auto --squash` or a `read_only` verification gate (`"continue": false` in `klim-handoff`) before the merge step.

## 5. Interactive drafting and report follow-ups in the Web UI

When you prefer a visual workflow, start the loopback dashboard:

```bash
klim ui
```

Open `http://127.0.0.1:4567`:

1. **Draft forms with a local agent.** On `/jobs/new`, `/chains/new`, `/prompts/new`, and `/scripts/new`, describe the goal in plain language inside the AI Draft card and click **Draft Form**. Klim runs your selected agent in an empty temporary directory (read-only) and fills the form fields for your review before saving. On `/chains/new`, if required jobs do not exist yet, Klim lists suggested jobs that you can create with one click.
2. **Launch follow-ups from any report.** Open any Markdown report in `/reports` and click **Follow-Up Job** or **Follow-Up Chain**. Klim pre-fills the AI Draft intent with the report filename so you can immediately spin up a verification or fix workflow.

## Related documentation

- [Getting started](/docs/getting-started/) for installation and first-job setup
- [Chain patterns](/docs/chain-patterns/) for per-issue waves, repository sweeps, verification loops, and what belongs in `AGENTS.md` vs a chain prompt
- [API and data contracts](/docs/cli-and-api/) for CLI exit codes, JSON schemas, and `klim-handoff` fields
- [Runbook](/docs/runbook/) for OS scheduler management and troubleshooting
