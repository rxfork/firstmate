---
name: swab-the-deck
description: >-
  Use when the captain invokes swab-the-deck or requests cleanup of completed Firstmate tasks, leftover task resources, or disposable temporary artifacts.
user-invocable: true
metadata:
  internal: true
---

# Swab the deck

Garbage-collect finished work and disposable leftovers in the current Firstmate home.
Clean up proven-safe candidates; ask the captain about every uncertain candidate individually instead of silently skipping it.
Invocation authorizes ordinary guarded cleanup, not merging, discarding unlanded work, or bypassing a safety refusal.

## Inventory

1. Load `operational-home-layout` and honor the session-lock and write boundaries in `AGENTS.md`.
   Resolve the current home explicitly and keep it fixed throughout the pass.
   A lock-refused session remains read-only.
2. Inspect this home's backlog, recorded task metadata, and reconciled current crew state.
   Inventory completed tasks with remaining resources, stale task records, and task-related temporary artifacts, including leftovers from earlier cleanup attempts.
   Use recorded ownership and exact paths, not a machine-wide search for names resembling Firstmate tasks.
   Persistent secondmates and other homes are not cleanup candidates; route their child-task cleanup to their owning supervisor rather than walking their state from here.
3. Classify each candidate as safe to remove, needed, or uncertain.
   For each removal, establish its owning task or producer, completion evidence, exact target, lack of live consumers, and where any unique output is retained.
   Age, a dead endpoint, a Done row, or a temporary-looking filename alone is insufficient evidence.
   Keep reports, deliverables, unresolved decisions, preferences, curated knowledge, and artifacts still used by another task.

## Clean up

1. For a finished ship, load `ship-landing`; for a finished scout, load `scout-completion` and retain its report outside the disposable worktree before cleanup.
   Follow those owners' completion and unresolved-decision gates.
   Claim the task's supervision lease through `bin/fm-lease.sh`, then run `bin/fm-teardown.sh <id>` with no flags in a separate tool call for that task.
   Use that call's output and exit status to determine the result, and release the lease afterward, including on failure.
   Follow the script header for partial-success handling and report any remaining warning or obligation.
2. Let teardown own the task's endpoint, worktree, runtime sidecars, and backlog transition.
   For a task record or sidecar left without enough metadata for guarded teardown, use its documented owner or take the uncertainty path below; do not reconstruct a destructive command by guessing.
   Apply only the configured Done-history retention through the configured backlog owner; do not invent a shorter retention policy or erase the durable completion artifact.
3. For other proven-disposable temporary artifacts, use the producing tool's cleanup operation when available.
   Direct deletion is limited to exact, inspected, home-owned scratch paths within existing write authority, after checking for unique contents and live references again immediately before removal.
   Verify path identity and containment without following symlinks into another location.
   A temporary artifact outside the home requires documented ownership and existing authority for that exact path; otherwise ask.
   Leave shared caches, credentials, active locks, watcher internals, pending messages, and validation evidence to their documented lifecycle owners.
4. Verify each attempted cleanup against its expected postcondition.
   Record removed, retained, failed, and uncertain items as distinct outcomes.
   Continue with independent safe candidates when one candidate blocks.

## Ask about uncertainty

For every uncertain item, investigate the narrow missing fact first.
If uncertainty remains, present that item individually: its task or exact path, what it contains or controls, why removal might be appropriate, what cannot be established, and the consequence of removal.
Ask one concrete question at a time, such as whether to keep a particular scratch directory or remove it after preserving a named output.
Wait for the answer before acting on that item, then revalidate its identity and current use.
A refusal must be quoted with its exact reason and routed through `stuck-crewmate-recovery`; permission to run this skill is not permission to force teardown or work around that refusal.
Apply any later explicit discard authorization only through the existing owner and within its exact approved scope.

Keep unanswered questions durable through `captain-hold-lifecycle` so a reset cannot lose them.
If the captain defers or is unavailable, retain the item and record the pending decision rather than treating it as silently skipped or successfully cleaned.

## Receipt

Summarize what was removed, what was retained and why, each failed cleanup with its diagnostic, and every item still awaiting a captain decision.
Report reclaimed space only when measured.
Call the pass complete only after every inventoried candidate has a verified outcome or an explicitly recorded pending decision.
This skill does not dispatch new work or merge changes to make a task eligible for cleanup.
