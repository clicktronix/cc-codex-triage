#!/usr/bin/env bash
# Read-only summary of the current worktree's Codex threads and required review.
set -u

SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SELF_DIR/lib.sh"

ROOT="$(bash "$SELF_DIR/state-dir.sh" --root)" || exit $?
cd "$ROOT" || exit 0
STATE_DIR="$(bash "$SELF_DIR/state-dir.sh" --read-only)" || exit $?

field_value() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1; }

BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
{ [ -n "$BRANCH" ] && [ "$BRANCH" != HEAD ]; } || BRANCH="(detached or unborn HEAD)"
CHANGES="$(git status --porcelain -uall 2>/dev/null | grep -c . | tr -d ' ')"

echo "cc-codex-triage status"
if git rev-parse --show-toplevel >/dev/null 2>&1; then
  echo "  repo branch : $BRANCH"
  echo "  working tree: ${CHANGES:-0} change(s)"
else
  echo "  directory   : $ROOT (no Git repository)"

fi
echo "  state dir   : $STATE_DIR (current context)"

if command -v codex >/dev/null 2>&1; then
  RAW="$(codex --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?' | head -1)"
  if [ -z "$RAW" ]; then
    echo "  codex CLI   : present (version unknown)"
  else
    echo "  codex CLI   : $RAW"
  fi
else
  echo "  codex CLI   : NOT FOUND on PATH"
fi

# A configuration Codex cannot load fails `login status` too, which reads as "not logged in".
if CONFIG_ERR="$(bash "$SELF_DIR/codex-config.sh")"; then
  CONFIG_FILE="$(printf '%s\n' "${CONFIG_ERR#*: }" | sed 's/:[0-9][0-9]*:[0-9][0-9]*:.*$//')"
  echo "  codex config : ERROR - Codex cannot load its configuration, so reviews fail until it is fixed"
  echo "      $CONFIG_ERR"
  echo "      file: $CONFIG_FILE"
fi

echo
echo "Threads:"
rows="$(bash "$SELF_DIR/thread-index.sh" --tsv)" || exit $?
if [ -z "$rows" ]; then
  echo "  (none)"
else
  while IFS=$'\t' read -r name topic rounds size last busy; do
    [ "$busy" = busy ] || busy=""
    printf '  %-30s rounds=%-3s size=%-8s last=%-16s %s\n' "$name" "$rounds" "$size" "$last" "$busy"
  done <<< "$rows"
fi

echo
echo "Required review:"
shopt -s dotglob
ANY=0
for STATE_FILE in "$STATE_DIR"/*.review-state; do
  [ -f "$STATE_FILE" ] || continue
  ANY=1
  NAME="$(basename "$STATE_FILE" .review-state)"
  STATUS="$(field_value "$STATE_FILE" status)"
  ELIGIBLE="$(field_value "$STATE_FILE" gate_eligible)"
  VERDICT="$(field_value "$STATE_FILE" verdict)"
  printf '  %-30s status=%-22s gate_eligible=%-5s verdict=%s\n' \
    "$NAME" "${STATUS:-?}" "${ELIGIBLE:-?}" "${VERDICT:--}"
  case "$STATUS" in
    APPROVED) echo "      authoritative check: review-state.sh check $NAME" ;;
    CAP_REACHED) echo "      round limit reached; see \"At the cap\" in references/required-review.md" ;;
    PENDING) echo "      one required-review round is claimed" ;;
  esac
  # The cap resets on every renewal, so only the total shows how long the review has run.
  if [ -f "$STATE_DIR/$NAME.review-loop" ]; then
    printf '      attempts=%s/%s renewals=%s rounds=%s\n' \
      "$(field_value "$STATE_DIR/$NAME.review-loop" attempts)" "$(field_value "$STATE_DIR/$NAME.review-loop" cap)" \
      "$(field_value "$STATE_DIR/$NAME.review-loop" renewals)" "$(bash "$SELF_DIR/round-counter.sh" "$STATE_DIR/$NAME.rounds")"
  fi
done
[ "$ANY" = 1 ] || echo "  (none)"

ARCHIVE_COUNT=0
ARCHIVE_BYTES=0
for ARCHIVE in "$STATE_DIR"/*.archive.*; do
  [ -f "$ARCHIVE" ] && [ ! -L "$ARCHIVE" ] || continue
  SIZE="$(wc -c < "$ARCHIVE" 2>/dev/null)" || { echo "cannot read archive: $ARCHIVE" >&2; continue; }
  ARCHIVE_COUNT=$((ARCHIVE_COUNT + 1))
  ARCHIVE_BYTES=$((ARCHIVE_BYTES + SIZE))
done
echo
echo "Archives: $ARCHIVE_COUNT file(s), $ARCHIVE_BYTES bytes retained in $STATE_DIR"
