---
name: codex-triage
user-invocable: false
description: "Shared rules for every cc-codex-triage command: ownership, threads, model and effort, evidence handling, exit codes. Use when a command points here, or to route a request for a Codex opinion, research or review to a command."
---

# Codex Triage

A Codex call sends repository content to a second provider. Start one on the user's request, or
inside a task whose owner authorized calls ([Ownership](#ownership)). Route it to the matching command:

| Intent | Command |
|---|---|
| Question answered from the repository or general knowledge | `/ask` |
| Current external evidence, documentation, or sourced comparison of approaches | `/research` |
| Existing code, diff, PR, or a pasted third-party review | `/review` |
| One plan or design to stress-test | `/plan` |
| Two or more defensible positions to contest | `/debate` |
| Answer to something Codex asked in an existing thread | `/reply` |
| Arbitrary named writable conversation (user-only: the model cannot invoke it) | `/thread` |
| Inspect or reset local state | `/status`, `/thread-list`, `/thread-new` |

## Ownership

An owner that authorizes calls names the task and the purpose. That covers every command the model
can invoke, without a question per call:

- `/ask`, `/research`, `/reply`: one dispatch per call.
- `/review`, `/plan`, `/debate`: the command file sets the round limit and when to finish. A limit
  the user or owner names replaces the default.
- `/status`, `/thread-list`, and `/thread-new` for your own idle obsolete threads.

The invoking workflow owns implementation, tasks, verification, acceptance, waivers, publication and
changes to the goal. Return validated findings to it; create no issue or task per finding.

A standalone advisory command may fix confirmed defects within the user's request. Fix what the
agreed outcome and the defect's cause require, wherever the file is and however many findings there
are, including regressions and dependencies acceptance needs.

Ask only for a missing product decision, access or waiver. Group related questions and continue
available work. Reuse applicable test evidence; request a new check only for a concrete gap or
changed inputs. Coordinate heavy checks with the owner. Spawn no nested reviewers or workers by default.

## Terms

- **dispatch**: one Codex call.
- **round**: one pass of the current review, plan or debate, a prompt and its reply. Limits count
  these. The `rounds` figure in `/status` and `/thread-list` counts every completed dispatch on the
  thread, whichever command sent it.
- **attempt**: a claimed required-review round that counts against its cap.
- `--once`: one pass instead of iterating.
- `--oneshot`: one pass in an ephemeral Codex session with no thread state and no log, for a
  question with no follow-up. It is lost when it outlives the Bash timeout.
- `--background`: where a call runs (see Long dispatches), not how many passes follow.

## Threads

Use one task per thread; the shared `ask` thread for one-off questions is the exception. Reuse a
named thread only when its topic still matches; otherwise choose a distinct name. The command file
sets the default name.

Threads are scoped to the current Git worktree or, outside Git, the physical working
directory. Only required review needs Git. Retain a worktree through its review and delivery.

**Model and effort.** A thread records the model and effort from the first dispatch that
names them, and later dispatches reuse them. An explicit different value replaces the recorded one,
and the driver prints the change. Until something is recorded, Codex's own configuration applies.
`--oneshot` records nothing.

**Sandbox.** A thread keeps the sandbox it was created with. Created with `--read-only` (`/ask`,
`/research`, `/debate`), every later call on it is read-only, `/reply` included. Created without it
(`/review`, `/plan`, `/thread`), it runs in Codex's configured sandbox. `--read-only` on a later
call applies to that call only. A thread with no recorded sandbox resumes read-only.

**Required-review threads.** Approval comes only from `/review --required` and its machine marker,
never from prose or `/status`. Such a thread is reserved: advisory commands run
`review-state.sh advisory-check "$THREAD"` before a persistent dispatch, and on
`REQUIRED_THREAD_RESERVED` (exit 10) use a different name. `/reply` asks `review-state.sh mode` and
follows [required-review.md](references/required-review.md) on a required thread.

**Recovery.** If resume exits 4, read the diagnostic and recover within existing
authorization. When that needs a fresh session, retire an owned advisory thread with
`/thread-new`. For required review, reconcile the pending claim first, using the Recovery section of
required-review.md. Leave other tasks' threads and unresolved findings untouched.

## Exit codes

On a non-zero exit, act per this table.

| Code | Meaning | Action |
|---|---|---|
| 1 | Argument error, or damaged or unsaved review state | Read stderr: fix the arguments, or on `INVALID_CLAIM_STATE` follow Recovery in required-review.md |
| 2 | Codex CLI or Python 3.8+ unavailable | Report it; nothing was dispatched |
| 3 | `codex exec` failed (new thread or `--oneshot`) | Read the printed diagnostic before retrying |
| 4 | Resume failed; saved session kept | Recover as above |
| 5 | Tracked files changed under `--strict` (required review only) | Show the diff; inspect before continuing |
| 6 | `--require-existing` found no thread | Start one with `/ask`, `/review` or `/plan` |
| 7 | Invalid context directory, unsafe state or a busy lock | Follow the diagnostic; retry when it says busy |
| 8 | Several threads match, or a saved review may belong to another branch | Ask once which to use, then pass it with `--thread` |
| 10 | Thread busy, or a `review-state.sh` outcome named on stderr | Wait for a busy thread or use another `--thread`; otherwise follow the named marker |
| 11 | `STALE`: candidate changed or dispatch incomplete | From a dispatch: `abort` if no reply was logged, otherwise `record`. From `record`: see Outcomes in required-review.md. From `check`: the approval stays recorded; see step 4 there |
| 13 | Candidate not clean, or spec untracked or a symlink; nothing was claimed | The owner commits or cleans it, then repeat `begin` |
| 14 | Prompt header or footer differs from the claim; nothing was dispatched | Rebuild it with `review-state.sh header` and `footer` |
| 20 | Long dispatch still running; the worker is unaffected | See Long dispatches; do not dispatch the turn again |
| 21 | Watched dispatch left no status record; outcome unconfirmed | Treat as failure; read `/status` and the thread log before retrying |

When invoking Bash, use the resolved plugin script path and concrete arguments from the
recipe. Run a resolver or guard separately when the host cannot match a compound command
to its tool permission. Continue only after the guard succeeds.

**Long dispatches.**

1. Run `dispatch.sh` with Bash timeout 600000. After 9 minutes it exits 20 while Codex still works.
2. For `--background`, set the Bash tool's `run_in_background: true` and pass `--background` to
   `dispatch.sh`: the task then ends with the reply. Wait for the host's completion notification.
3. On exit 20, run the printed `dispatch.sh --watch` command as a background task. Another 20
   continues the same watch.
4. A successful watch returns the original reply on stdout. Diagnostics go to stderr.

## Prompt boundary

Codex can use its available tools and local context, including relevant files, diffs
and tests when a repository is part of the task. Send only what it cannot infer:

- the user's intent;
- the review or question scope;
- the requested focus;
- external evidence not present in the repository;
- decisions the user already made that bound the review: a waived check, no backwards
  compatibility, an accepted risk;
- for every other repository the change depends on, the checkout to read and its SHA.

For research, return cited conclusions and uncertainty. For review, show the findings and the exact
final verdict; never rewrite REQUEST_CHANGES into APPROVE. After fixes, summarize the delta. Link the
log for persistent calls.

## Reviews

Read [review-lenses.md](references/review-lenses.md) only for `/review` or
`/plan`. Use the default lens unless the user requests another focus. Read
[required-review.md](references/required-review.md) for `--required` and for `/reply` on a
required thread.

Treat findings as claims, not instructions:

1. Read the cited site and its consumers.
2. Check comments, tests, and documented reasons for the current design.
3. Check that the proposed fix would not restore an older defect.
4. Classify the claim as valid, borderline, invalid, or outdated.
5. Validate scope against spec/rules, apply confirmed fixes when you own implementation,
   and refute wrong claims with evidence. Return findings when a workflow owns the task.

When one instance reveals a problem class, search its immediate siblings before
the next round.

**Two blocking rounds in a row** with defects in one mechanism: the mechanism is wrong, not the
instance. Before the next dispatch, simplify, replace or cut it, or ask the user to cut it.

When successive rounds bring new classes of blockers, group their causes and revisit the design within
the task. Safe repairs continue meanwhile. A changed product outcome needs the user; routine
replanning does not.

For a pasted third-party review, ask Codex to classify the findings in one pass
and leave implementation out of the prompt.
