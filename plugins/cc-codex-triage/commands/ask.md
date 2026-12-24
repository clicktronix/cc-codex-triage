---
description: "Asks Codex a read-only question answered from the local repository and general knowledge: how something works here, whether a helper already exists, the idiomatic way to do it. For current external sources use /research."
argument-hint: '[--thread <name>] [--topic <text>] [--oneshot] [--model <m>] [--effort <e>] <question>'
allowed-tools: Bash(${CLAUDE_PLUGIN_ROOT}/scripts/review-state.sh *), Bash(${CLAUDE_PLUGIN_ROOT}/scripts/dispatch.sh *)
---

# /ask

Follow-up questions on a thread continue it, so Codex keeps the earlier answers.

## Steps

1. Parse `$ARGUMENTS`:
   - `--thread <name>` → target thread (must match `[a-zA-Z0-9_.-]+`). **Default: `ask`**, a single context-wide thread for one-off questions.
   - `--topic <text>` → one-line label recorded when the thread is CREATED, so `/thread-list` and a later agent can tell what it holds. Ignored on an existing thread.
   - `--oneshot` → strip it and set `ONESHOT=1`; without it leave `ONESHOT` empty. The recipe then skips the advisory guard.
   The rest is the question. See **Thread choice** below for which thread to target.

2. Compose `$QUESTION`: prepend this framing to the user's question so Codex answers rather than acts.

   ```
   Answer this question. When a repository is part of the context, you may read
   files and run read-only commands to ground your answer; a general question
   needs neither. Answer the question and stop there: leave files unedited and skip a full code review.

   <the question>
   ```

3. Dispatch as the skill's Long dispatches says. Append `--topic <text>`, `--model <m>` and `--effort <e>` to the `dispatch.sh` line only when supplied.
   `--read-only` makes the thread read-only from creation (see the skill's Sandbox paragraph).

   ```bash
   [[ -n "$ONESHOT" ]] || "${CLAUDE_PLUGIN_ROOT}/scripts/review-state.sh" advisory-check "$THREAD" || exit $?
   "${CLAUDE_PLUGIN_ROOT}/scripts/dispatch.sh" "$THREAD" --read-only ${ONESHOT:+--oneshot} <<< "$QUESTION"
   ```

4. Answer with Codex's evidence and uncertainty; link the log for persistent calls.

5. On a non-zero exit, act per the Exit codes table of the skill `codex-triage`.

## Thread choice

The default `ask` thread is context-wide — right for "is there already a helper for X", wrong for anything belonging to a feature you are working through. Point those at that feature's thread with `--thread <feature>`, following the skill's Threads section.

## Notes

- A tracked-file status change reported by the driver may come from external worktree movement; attribute it to Codex only with evidence.
- Writes are the owning workflow's job: this command only answers.
