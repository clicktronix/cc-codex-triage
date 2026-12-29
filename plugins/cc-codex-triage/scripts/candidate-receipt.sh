#!/usr/bin/env bash
# Source in the driver while its dispatch lease is held. Clean Git content is
# identified by HEAD/tree; these endpoint checks are not a continuous snapshot.
required_field() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1; }
required_identity_matches() {
  local status head tree
  status="$(git status --porcelain -uall --ignore-submodules=none)" || return 1
  head="$(git rev-parse --verify HEAD)" || return 1
  tree="$(git rev-parse --verify 'HEAD^{tree}')" || return 1
  [[ -z "$status" && "$head" == "$REQUIRED_HEAD" && "$tree" == "$REQUIRED_TREE" ]]
}
required_receipt_write() {
  local temporary
  temporary="$(mktemp "$REQUIRED_RECEIPT.tmp.XXXXXX")" || return 1
  if printf 'claim_token=%s\nhead=%s\ntree=%s\nstatus=%s\n' \
      "$REQUIRED_CLAIM" "$REQUIRED_HEAD" "$REQUIRED_TREE" "$1" > "$temporary" \
      && mv -f "$temporary" "$REQUIRED_RECEIPT"; then return 0; fi
  rm -f "$temporary"
  return 1
}
required_dispatch_start() {
  REQUIRED_CLAIM=""
  local candidate="$STATE_DIR/$THREAD.candidate" path
  REQUIRED_RECEIPT="$STATE_DIR/$THREAD.dispatch-receipt"
  for path in "$REQUIRED_RECEIPT" "$STATE_DIR/$THREAD.approved" "$candidate" "$STATE_DIR/$THREAD.last-usage.json" "$STATE_DIR/$THREAD.last-usage.json.tmp"; do
    [[ ! -L "$path" && ( ! -e "$path" || -f "$path" ) ]] || return 7
  done
  # A thread with required state takes only its pending claim, so a direct or /thread dispatch
  # is refused here, before it could revoke the recorded approval.
  if $WRITE || [[ "$(required_field "$STATE_DIR/$THREAD.review-state" status)" != PENDING ]]; then
    local mode
    mode="$(bash "$SELF_DIR/review-state.sh" mode "$THREAD")" || return $?
    if [[ "$mode" == required ]]; then
      echo "REQUIRED_THREAD_RESERVED: use the required review protocol for this thread" >&2
      return 10
    fi
  else
    # A dispatch may have completed between preflight and this lease.
    # Keep its receipt intact for record, even on a direct driver invocation.
    local rounds
    rounds="$(bash "$ROUND_HELPER" "$ROUNDS_FILE")" || return 7
    if [[ "$rounds" != "$(required_field "$candidate" round_before)" ]]; then
      echo "ROUND_COMPLETED: record the finished reply before another dispatch" >&2
      return 10
    fi
  fi
  # Even a failed new reply makes the previous permission to deliver obsolete.
  rm -f "$STATE_DIR/$THREAD.approved" "$REQUIRED_RECEIPT" || return 7
  [[ -f "$candidate" ]] || return 0
  [[ "$(required_field "$STATE_DIR/$THREAD.review-state" status)" == PENDING ]] || return 0
  REQUIRED_CLAIM="$(required_field "$candidate" claim_token)"
  REQUIRED_HEAD="$(required_field "$candidate" head)"
  REQUIRED_TREE="$(required_field "$candidate" tree)"
  if [[ -z "$REQUIRED_CLAIM" ]] || ! required_identity_matches; then
    echo "STALE: required dispatch does not match the claimed clean candidate; abort this attempt and prepare the candidate" >&2
    return 11
  fi
  required_receipt_write started
}
required_dispatch_finish() {
  [[ -n "$REQUIRED_CLAIM" ]] || return 0
  if ! required_identity_matches; then
    echo "STALE: candidate changed during required dispatch; the reply remains evidence, not approval" >&2
    return 11
  fi
  required_receipt_write complete
}
