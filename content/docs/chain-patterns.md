---
title: Chain Patterns
description: Linear chain patterns for per-issue waves, repo-wide sweeps, and verification loops using the klim-handoff envelope.
category: Guides
order: 4
lang: en
kind: doc
source_doc: docs/chain-patterns.md
---
# Chain patterns

Klim chains run existing jobs linearly, passing structured context from one step to the next through the `klim-handoff` envelope (see [API and data contracts](/docs/cli-and-api/#structured-handoff-envelope-klim-handoff) for field definitions). Chains are not a workflow engine with branches: ordering across independent waves belongs to an external runner (a script, cron job, or scheduler outside Klim).

These patterns are prose and step lists, not importable JSON assets. Klim ships no prompt library and no example chain/job JSON; author your own jobs and prompts, and use placeholders such as `<data_dir>`, `<org>/<repo>`, `<base>`, and `<chain_id>` in shared documentation. See [CONTRIBUTING.md](https://github.com/ozgurulukir/klim/blob/master/CONTRIBUTING.md) and the [klim skill](https://github.com/ozgurulukir/klim/blob/master/skills/klim/SKILL.md#chain-recipes).

## Per-issue wave

One chain per issue, with an external runner ordering waves by prerequisites.

```text
implement -> read-only review -> fix -> merge
```

### Step order

1. **Implement:** an isolated `worktree_autonomous` step resolves the issue, runs the repo's gates, pushes its `klim/...` branch, and opens a draft PR. Its handoff carries the issue id, PR number, branch, and check status in `data`.
2. **Read-only review:** a `read_only` step inspects the PR diff and reports concrete findings in `data` and a human summary in `summary`.
3. **Fix:** a `worktree_autonomous` step continues on the same `klim/...` branch, pushes fixes, and re-reads check status.
4. **Merge:** a step that reads required check status itself and merges only when green.

### Ordering and stop conditions

The external runner checks whether depended-on issues/PRs are closed before launching a wave; if a prerequisite is open, emit a handoff stop with a short `blocker` rather than doing partial work. Inside the chain, stop with `continue: false` and a short `blocker` when a required check is red or a real blocker appears in `data`/`blocker`; normal and no-op steps always emit `continue: true` (see the [chain authoring checklist](https://github.com/ozgurulukir/klim/blob/master/skills/klim/SKILL.md#chain-authoring-checklist)).

## Repository sweep

One chain over the whole queue, rather than one chain per issue.

```text
solve issues -> review opened PRs -> merge in dependency order and sync base
```

### Step order

1. **Solve issues:** produce one PR per issue; stack PRs when files overlap so each PR stays reviewable.
2. **Review opened PRs:** verify each PR in `read_only` mode and record status and blockers in `data`.
3. **Merge in dependency order and sync base:** never merge a dependent before its prerequisite. After merging a prerequisite, retarget and rebase the dependent onto the fresh base, re-run checks, then merge.

### Base freshness

Klim cuts worktrees from local refs and only fetches with `--fetch` / `KLIM_FETCH_BEFORE_RUN=1`, so start by fetching the repo's real default branch (`git fetch origin <base>`) and rebasing or fast-forwarding. Name the actual default branch in prompts and `base_ref`, never a placeholder.

## Verification loop

A merge step must never trust the previous handoff blindly: a handoff is an agent-produced report, not proof that CI passed or that the branch is still current.

### Check status and failing-log read

1. After pushing, read the forge's check status for the PR/branch.
2. If a required check is pending, stop with `continue: false` and a short `blocker` in the handoff; if it failed, read the failing log.
3. Fix the failure on the same branch, push, and re-read check status before ending the step.
4. Only merge when required checks are green and branch protection is enabled; `--admin` or forcing a merge is never valid chain behaviour.

### Workspace modes

Use `worktree_autonomous` for steps that push or manage PRs, and `read_only` only when a step is truly read-only (the chain linter flags write commands in `read_only` steps).

## What belongs where

### Repository `AGENTS.md` / `CONTRIBUTING.md`

Keep durable, repo-specific facts there: default branch, test/lint/format commands, CI conventions, architecture invariants, and review rules. Reference these files from chain prompts or load them via a `repos.json` profile using `{{repo.gates}}`, `{{repo.base_ref}}`, `{{repo.gh_slug}}`, `{{repo.invariants}}`, and `{{repo.test_isolation}}` tokens (unknown tokens stay literal).

### Chain prompt or `--suffix-file`

Keep task-specific instructions there: which issue or PR to handle, the prerequisite gate, the CI self-check, and the output conventions (machine-readable ids/status in `data`, short `blocker`, human `summary`). Do not duplicate the repo's full contributor guide in every step prompt, and never commit personal prompts, personal paths, or account-specific identifiers.
