---
description: "Stress-tests one plan or architecture decision that is not implemented yet, in a persistent Codex thread: gaps, risks and sequencing problems before executing it."
argument-hint: "[--lens <name>] [--thread <name>] [--topic <text>] [--once] [--oneshot] [--cap N] [--model <m>] [--effort <e>] [--background] <plan or question>"
allowed-tools: Read, Bash(${CLAUDE_PLUGIN_ROOT}/scripts/thread-name.sh *), Bash(${CLAUDE_PLUGIN_ROOT}/scripts/review-state.sh *), Bash(${CLAUDE_PLUGIN_ROOT}/scripts/dispatch.sh *)
---

# /plan

Stress-test a plan, revise validated gaps, and resume until `APPROVE`, only
optional comments remain, or the round cap is reached.

## Steps

1. Parse leading flags. The default thread comes from
   `${CLAUDE_PLUGIN_ROOT}/scripts/thread-name.sh plan`; default lens is
   `stress-test`; default cap is 5. Iteration, `--once`, `--oneshot` and `--background`
   follow the skill's Terms. Set `ONESHOT=1` if `--oneshot` was passed (it skips the advisory guard below and makes the call ephemeral); otherwise leave `ONESHOT` empty. Set `BACKGROUND=1` for `--background` and run the recipe as a background Bash task. A clearly different artifact needs a new thread.

2. On the initial dispatch, read the selected plan focus and output contract from
   `${CLAUDE_PLUGIN_ROOT}/skills/codex-triage/references/review-lenses.md` and
   append the plan text or repo path. On resume, send only what changed and ask
   Codex to re-check its previous objections before finding new ones.

3. Dispatch. Append `--topic <text>`, `--model <m>` and `--effort <e>` to the `dispatch.sh` line only when supplied.

   ```bash
   [[ -n "$ONESHOT" ]] || "${CLAUDE_PLUGIN_ROOT}/scripts/review-state.sh" advisory-check "$THREAD" || exit $?
   "${CLAUDE_PLUGIN_ROOT}/scripts/dispatch.sh" "$THREAD" ${ONESHOT:+--oneshot} ${BACKGROUND:+--background} <<< "$PROMPT"
   ```

4. Show findings and the exact verdict; link the log for persistent calls. Validate objections before revising the plan. If a
   claim is wrong, refute it with evidence rather than reshaping the plan around
   it. In an owning workflow return findings and let it continue the task.

5. On a non-zero exit, act per the Exit codes table of the skill `codex-triage`.
