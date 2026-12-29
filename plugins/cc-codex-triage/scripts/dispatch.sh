#!/usr/bin/env bash
# cc-codex-triage — dispatch that survives the caller's timeout.
#
# usage: dispatch.sh <thread> [--background] [driver flags...]   (prompt on stdin)
#        dispatch.sh --watch <thread> <pid> <log-offset> [<context-directory>]
#
# Same contract as codex-thread.sh: prompt in, reply on stdout and nothing else,
# status on stderr, driver exit codes.
# The two outcomes that are this wrapper's own take codes outside the driver's
# range — 20 handoff (worker STILL RUNNING), 21 outcome unconfirmed — since
# reusing 3 ("codex exec failed") would make a live dispatch look like a dead one.
#
# WHY: the Bash tool caps a foreground call at 600 s, its maximum. A branch
# review runs longer, and the dispatch simply died — the round vanished and the
# paid Codex run finished into nowhere.
#
# Detach is about process survival, not response delivery:
#   1. spawn the worker in its own session, out of reach of whatever kills us;
#   2. wait for it HERE, bounded below the caller's ceiling.
# So a short dispatch answers in-turn exactly as a direct call did; only one
# that would have been KILLED behaves differently, handing off instead. Re-run
# the watcher named in the message to collect it; the thread is untouched.
#
# --background says the caller itself runs as a background task, with no ceiling to stay under: it
# waits for the reply, so the task ends when there is one instead of failing with a handoff.
#
# --oneshot has no thread state to hand off, so it falls through to a direct
# call and keeps the old ceiling — a throwaway is cheap to repeat.
set -u
SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
DRIVER="$SELF_DIR/codex-thread.sh"
WATCHER="$SELF_DIR/detach-watch.sh"

if [ "${1:-}" = --watch ]; then
  [ "$#" -eq 4 ] || [ "$#" -eq 5 ] \
    || { echo "usage: dispatch.sh --watch <thread> <pid> <log-offset> [<context-directory>]" >&2; exit 1; }
  # The caller may have moved to another worktree since; the watch belongs to the one it was printed for.
  [ "$#" -eq 4 ] || export CLAUDE_PROJECT_DIR="$5"
  export CC_WATCH_PORCELAIN=1
  exec bash "$WATCHER" "$2" "$3" "$4"
fi

# Foreground wait, inside the caller's 600 s ceiling with room for the handoff
# message. Length-bounded: a 20-digit value makes every `[` comparison error out.
WAIT="${CC_DISPATCH_WAIT:-540}"
case "$WAIT" in ''|*[!0-9]*) WAIT=540 ;; esac
[ "${#WAIT}" -le 6 ] || WAIT=540

# Walked as option/VALUE pairs, the same grammar codex-thread.sh parses. A
# value-blind scan took the first non-flag word, so `--model gpt-5-codex
# review-branch` made this watch a thread called "gpt-5-codex" while the driver
# correctly dispatched to review-branch — the handshake succeeded and the
# watcher then polled a thread that does not exist.
THREAD=""; WRITE=false; ONESHOT=false; BACKGROUND=false; skip_next=false; ARGS=()
for a in "$@"; do
  if $skip_next; then skip_next=false; ARGS+=("$a"); continue; fi
  case "$a" in
    --background) BACKGROUND=true; WAIT="${CC_DETACH_WATCH_TIMEOUT:-2700}"; continue ;;   # ours: the driver never sees it
    --oneshot) ONESHOT=true ;;
    --write) WRITE=true ;;
    --detach)  ;;                                  # we add it ourselves
    --model|--effort|--topic) skip_next=true ;;
    -*)        ;;
    *)         [ -n "$THREAD" ] || THREAD="$a" ;;
  esac
  ARGS+=("$a")
done
set -- ${ARGS[@]+"${ARGS[@]}"}
[ -n "$THREAD" ] || { echo "usage: dispatch.sh <thread> [--background] [driver flags...]" >&2; exit 1; }

PROMPT="$(cat)"

# A oneshot call keeps no thread, so it can neither use nor satisfy a claim on the name it borrows;
# the driver skips the claim for it too. It runs before preflight and in the foreground.
if $ONESHOT; then
  printf '%s' "$PROMPT" | bash "$DRIVER" "$@"
  exit $?
fi

# While a required claim is live on this thread, the prompt is checked against it before anything is
# paid for — whatever the prompt's first line says. Without a claim this is a no-op.
printf '%s' "$PROMPT" | bash "$SELF_DIR/review-state.sh" preflight "$THREAD" >/dev/null
rc=$?
if [ "$rc" -ne 0 ]; then
  if [ "$rc" -eq 14 ]; then echo "dispatch.sh: nothing was dispatched. Build the prompt from review-state.sh header $THREAD and footer $THREAD, then retry this claim." >&2; fi
  exit "$rc"
fi

# Detach. A missing runtime cannot be repaired by retrying in the foreground.
# Only read-only calls may fall back to a direct call after an uncertain launch.
LAUNCH="$(printf '%s' "$PROMPT" | bash "$DRIVER" "$@" --detach 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] || ! printf '%s' "$LAUNCH" | grep -q '^DETACHED pid='; then
  printf '%s\n' "$LAUNCH" >&2
  [ "$rc" -eq 2 ] && exit "$rc"
  if $WRITE; then
    case "$rc" in 1|6|7|10) exit "$rc" ;; esac
    echo "dispatch.sh: edit outcome unconfirmed. Inspect /status, the log and the diff before retrying." >&2
    exit 21
  fi
  printf '%s' "$PROMPT" | bash "$DRIVER" "$@"
  exit $?
fi

PID="$(printf '%s' "$LAUNCH" | sed -n 's/^DETACHED pid=\([0-9][0-9]*\).*/\1/p' | head -1)"
OFF="$(printf '%s' "$LAUNCH" | sed -n 's/.*log-offset=\([0-9][0-9]*\).*/\1/p' | head -1)"
[ -n "$OFF" ] || OFF=0

CC_WATCH_PORCELAIN=1 CC_DETACH_WATCH_TIMEOUT="$WAIT" bash "$WATCHER" "$THREAD" "$PID" "$OFF"; wrc=$?
if [ "$wrc" -eq 20 ]; then
  echo "dispatch.sh: still running after ${WAIT}s — the worker is UNAFFECTED. Deliver it with this background task:" >&2
  printf '  "%s/dispatch.sh" --watch %s %s %s "%s"\n' \
    "$SELF_DIR" "$THREAD" "$PID" "$OFF" "$(bash "$SELF_DIR/state-dir.sh" --root)" >&2
  $BACKGROUND || echo "A dispatch that is itself a background task waits for its reply with --background." >&2
fi
exit "$wrc"
