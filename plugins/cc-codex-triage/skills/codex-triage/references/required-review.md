# Required review

Contents: [Steps](#steps) · [Outcomes](#outcomes) · [At the cap](#at-the-cap) ·
[Candidate stability](#candidate-stability) · [Recovery](#recovery)

A required round only approves the clean HEAD/tree captured before dispatch.
The first round pins base, spec, and cap for the life of the thread; `renew` keeps them.

## Steps

1. Claim the round before the dispatch:

   ```bash
   "${CLAUDE_PLUGIN_ROOT}/scripts/review-state.sh" begin "$THREAD" --base "$BASE" --spec "$SPEC_PATH"
   ```

   - The printed line holds `claim=<token>`. Pass that value to `abort` or `record` as `$CLAIM_TOKEN`.
   - Append `--cap <n>` (1–7) only to pin another cap than 7 on a new thread.
   - If the claim was interrupted, repeat `begin` for the same candidate to finish it.
   - A refusal blocks this review attempt and delivery, not unrelated safe work. Preserve WIP; let
     the owner prepare a clean candidate instead of downgrading the gate.
   - `CONTRACT_EXISTS` names the thread that already reviews this base and spec: continue or renew there.
   - A base equal to the candidate is refused, since the range holds nothing to review.

   After merging the target into an approved candidate, confirm the second parent is the intended
   target tip and follow [Integration round](#integration-round). For final fixes after exhaustion, see [At the cap](#at-the-cap).

2. Compose `$PROMPT`:
   - Every round: the intent and the full base-to-candidate scope. A closing or integration round
     takes its scope from the generated header instead.
   - First round: the chosen lens. Later rounds: what changed and which findings to re-check.
   - No verdict instruction: the generated footer is the only one.

3. Dispatch it between the generated header and footer, with mutation detection enabled:

   ```bash
   { "${CLAUDE_PLUGIN_ROOT}/scripts/review-state.sh" header "$THREAD" && printf '%s\n' "$PROMPT" \
       && "${CLAUDE_PLUGIN_ROOT}/scripts/review-state.sh" footer "$THREAD"; } \
     | "${CLAUDE_PLUGIN_ROOT}/scripts/dispatch.sh" "$THREAD" --strict
   ```

   Append `--model` / `--effort` only when supplied. To keep working in another worktree meanwhile,
   run it as a background Bash task and add `--background`. During a long-dispatch handoff the claim
   stays live; wait for its watcher before recording.

   If the dispatch failed before writing a completed record, release the claim, which returns its attempt:

   ```bash
   ABORT_REASON=dispatch-failure  # or timeout / tool-failure
   "${CLAUDE_PLUGIN_ROOT}/scripts/review-state.sh" abort \
     "$THREAD" "$ABORT_REASON" "$CLAIM_TOKEN"
   ```

   A successful `abort` prints `ABORTED` and exits 10; begin again. If it reports `ROUND_COMPLETED`,
   use `record` instead.

4. Record every reply, `REQUEST_CHANGES` included. On approval, check the exact candidate:

   ```bash
   "${CLAUDE_PLUGIN_ROOT}/scripts/review-state.sh" record "$THREAD" "$CLAIM_TOKEN" || exit $?
   "${CLAUDE_PLUGIN_ROOT}/scripts/review-state.sh" check "$THREAD"
   ```

   The final command prints review evidence for the owner's candidate:

   ```text
   CC_CODEX_REQUIRED_REVIEW APPROVE thread=<thread> head=<sha> tree=<sha> base_sha=<sha> spec_path=<path>
   ```

   `check` exits 11 while the checkout differs from the approved candidate; the approval stays recorded. Set other
   changes aside without discarding them and repeat `check`. A newer commit needs its own round. The owner applies its separate publication permissions.

### Integration round

`begin … --integration` reviews a merge of the target into an approved candidate and holds no attempt.

- HEAD is a merge whose first parent is the approved candidate, with nothing else in it. Conflict
  resolutions belong to the merge. An edit to a file Git merged without a conflict goes into its own
  commit and a normal round.
- After `abort` or the first `NO_FINDINGS`, claim the same merge again with `--integration`.
- After any other result without approval, use a normal round; with none left, see [At the cap](#at-the-cap).

## Outcomes

A round without approval spends its attempt, except where noted. An integration or closing round
holds none.

- `REQUEST_CHANGES`: return the validated findings to the owning workflow. This command
  edits nothing, commits nothing and invents no approval. Explain a refuted finding or
  a user-authorized waiver, but only a fresh round can return `APPROVE`. Tracking an issue
  does not resolve a defect.
- `NO_FINDINGS`: `REQUEST_CHANGES` without one located finding, a `path:line` whose path is a file of
  the reviewed trees or an existing file outside them. Ask for locations and repeat the round.
  The first such rejection in a set returns its ordinary attempt. Each integration gets one
  retry per merge. A closing round gets none. Further unlocated rejections count as `REQUEST_CHANGES`.
- `NO_DECISION`: the reply does not hold exactly one bare `APPROVE` or `REQUEST_CHANGES` line, outside
  code fences and last. Begin again and name what was wrong with the reply.
- `NO_REPLY`: no dispatch completed for the claim. Nothing is spent; `abort` it.
- `STALE (dispatch_incomplete)`: the call failed, or the candidate changed during it. Read the dispatch
  error, and remove or ignore a file the reviewer's command left behind, before the next round.
- `STALE` for any other reason: the reply was not sent with its header and footer, or cannot be matched
  to the claim. Begin again.

## At the cap

The set of rounds is used up, whatever its last result was. An approval already recorded still
covers its own candidate. Take the first step that applies:

1. **There are fixes since the last verdict and the closing round is unused.** Commit them and claim
   `begin … --closing`, without asking. It reviews only those changes, and its `APPROVE` covers the
   candidate. Each set has one closing round: any reply spends it, a `STALE` one too, and a failed
   call does not. On `CLOSING_REFUSED` go on to step 2.
   After an approval, return optional notes to the owner; do not fix them on this candidate.
2. **The user already authorized more rounds.** Go to step 4. One authorization covers one renewal.
3. **Otherwise stop rounds and delivery.** Report the missing approval to the owner once and continue
   safe repairs. Ask the user to choose:
   - simplify or cut the mechanism that keeps failing; offer this first when there is one;
   - authorize N more rounds. Budget for N calls, one extra for a retry after the first
     `NO_FINDINGS` and one for closing. Integration rounds and failed calls can add more.
   - stop.
4. **Renew on the same thread** with the number the user named, 1 up to the pinned cap. If they named
   none, omit `--rounds`; the set is then the whole cap:

   ```bash
   "${CLAUDE_PLUGIN_ROOT}/scripts/review-state.sh" renew "$THREAD" --by "owner: $USER_WORDS" --rounds "$ROUNDS"
   ```

   Then claim a normal round.

A new thread name or `/thread-new` is not a way to more rounds: a second thread on the same base and
spec is refused, and a reset loses the contract. `/status` shows renewals and total rounds.

## Candidate stability

The driver checks the clean HEAD/tree before and after the call. These are endpoint checks, so the
owner must keep the candidate stable from `begin` until the dispatch ends.
Claiming a new round supersedes the earlier approval. A rejected advisory call preserves it.

Keep the initial literal base SHA when the target branch advances: integrate the target
in the owning workflow, refresh affected evidence, and review the new candidate in this
thread.

## Recovery

A pending claim whose token was lost: read the `claim_token` line of `<thread>.candidate` in
the state directory (`/status` prints it), then `record` when its dispatch completed or
`abort` otherwise.

A session that is gone (resume keeps exiting 4): `abort` the claim, then do steps 3 and 4 below.

On `INVALID_CLAIM_STATE`:

1. Inspect the claim, loop, logs and receipts; a malformed claim does not necessarily
   invalidate the round count in `.review-loop`.
2. Restore an intact matching snapshot if available, writing only fields it records. Otherwise go on.
3. Establish the authorized rounds that remain, counting completed or unresolved claims as used.
   Corruption itself adds none. When none remain or the count is unknown, ask the user for rounds.
4. Reset your owned idle thread with `/thread-new`, claim `begin … --cap <those rounds>`, and carry
   unresolved findings forward.
