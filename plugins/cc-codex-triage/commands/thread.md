---
description: Start or resume a named Codex conversation. Only an explicit --write permits edits for this message.
argument-hint: "[--write] [--topic <text>] [--oneshot] [--model <m>] [--effort <e>] <thread-name> <message>"
allowed-tools: Bash(${CLAUDE_PLUGIN_ROOT}/scripts/state-dir.sh *), Bash(${CLAUDE_PLUGIN_ROOT}/scripts/review-state.sh *), Bash(${CLAUDE_PLUGIN_ROOT}/scripts/dispatch.sh *)
disable-model-invocation: true
---

# /thread

1. Parse leading flags in any order. Require a name matching `[a-zA-Z0-9_.-]+` and a message.
   Keep the message intact. Set `ONESHOT=1` for `--oneshot`, otherwise leave it empty.
   Only if the user passed `--write` on this message, run
   `"${CLAUDE_PLUGIN_ROOT}/scripts/state-dir.sh" --root`. Confirm this is the intended checkout
   (`CLAUDE_PROJECT_DIR` takes precedence over the shell directory). State the scope of edits,
   then insert the literal `--write` after the thread name in the dispatch below.
2. Follow the skill's Long dispatches instructions. Append `--topic <text>`,
   `--model <m>` and `--effort <e>` to the `dispatch.sh` line only when supplied.

   ```bash
   [[ -n "$ONESHOT" ]] || "${CLAUDE_PLUGIN_ROOT}/scripts/review-state.sh" advisory-check "$THREAD" || exit $?
   "${CLAUDE_PLUGIN_ROOT}/scripts/dispatch.sh" "$THREAD" ${ONESHOT:+--oneshot} <<< "$PROMPT"
   ```

3. Show Codex's reply. After `--write`, inspect the diff in that checkout even on failure and verify the edits.
   Follow the skill's Exit codes on failure. Never retry with write access silently.
