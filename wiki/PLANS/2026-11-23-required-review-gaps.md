# Required review: gaps found in the field

Goal: a required review stops losing approvals and paid rounds, and the round limit stops being
avoidable by the routes seen in real thread logs (132 required rounds on 29 threads). An advisory
review gets a truthful instruction about its limit, and the threads pane stops accumulating old
review rows.

## Acceptance criteria

1. A `begin` refused at the cap writes nothing over a recorded approval: `check` still prints the
   marker for the approved candidate, and `--integration` still finds it. `renew` is accepted at
   `CAP_REACHED`, and for a used-up cap that still reads `APPROVED` once that approval no longer
   covers the candidate; it is refused while the approval covers it.
2. `renew <thread> --by <who> [--rounds N]` starts a set of N rounds, N from 1 to the pinned cap;
   without the flag the set is the whole cap. The cap stays pinned and `.review-loop` keeps its
   version 1 field set.
3. One required contract exists per base SHA and spec path in a state directory. The spec path
   is compared and stored as Git tracks it, so `docs/./spec.md` and `docs/spec.md` are one
   contract, also against state an earlier version saved under another spelling; a thread saved
   that way resumes and keeps its spelling. `begin` on a second thread answers `CONTRACT_EXISTS` (exit 10), names the holder
   and leaves no state. Two first claims that race do not both succeed, and a first claim
   interrupted before its check is checked when it is repeated. A reset of the holder frees the
   contract.
4. A `REQUEST_CHANGES` reply without a located finding returns its attempt once per set of rounds;
   the next one counts: it is recorded as `REQUEST_CHANGES` with reason `unlocated_findings`, or
   at the cap as `CAP_REACHED` with a refusal that says the reply located nothing. An integration
   round reserves no attempt: its first such reply is free, its second is `REQUEST_CHANGES`, and
   neither spends the attempt a normal round may have returned.

   What counts as a located finding is a closed definition, and the footer tells the reviewer to
   cite that way (`path:line`, the path from the repository root, in a code span when it has
   spaces). A location is a citation `<path>:<line>`:
   - The path is taken whole. It is the content of a code span (backtick runs of equal length)
     that holds the citation or ends right before the colon; otherwise the word before the colon,
     as written, or without trailing formatting quotes, leading brackets or quotes, or the link
     text up to `](`.
   - The path names a file when it is, as written, a file tracked in the candidate or in its base,
     bare, after `./`, or after the worktree's own absolute path; or when the file system resolves
     it to a file, which inside the worktree must be tracked and outside it only has to exist (a
     finding in a consumer repository). The script normalizes nothing itself: `..`, a symlinked
     directory and a trailing slash are resolved by the file system or not at all.
   - Everything else is, by this definition, not a location: a directory, a submodule, an
     ignored file, a link address, a path through a missing directory, a deleted file reached
     through `..`, a name with spaces outside a code span, a tracked name that is only the end
     of the cited one, `localhost:3000`, `node:20`, `sha256:1`, `step:2`. A reply that cites
     only such things is `NO_FINDINGS`, which asks once for locations and then counts.
5. `footer <thread>` prints the closing lines of a required prompt. While a claim is pending,
   `preflight` (and so `dispatch.sh`) exits 14 without dispatching unless the prompt ends with
   exactly those lines, and `record` refuses a round whose logged prompt does not, as it does for
   the header (`STALE`, `prompt_scope_mismatch`). `verdict.sh` ignores trailing spaces, tabs and CR on reply lines and
   still rejects a verdict line that carries anything else.
6. A round whose candidate changed during the call is `STALE (dispatch_incomplete)` and lists the paths in the way, twenty and a count of the rest; a change after the call is for `check` to refuse. The footer asks the reviewer to leave the
   worktree as found. The sandbox of a required round is unchanged.
7. `--integration` is accepted only for a merge that differs from the tree
   `git merge-tree --write-tree` computes from its two parents in nothing but the files Git reports
   as conflicted: their resolution is part of the merge the round reads. An edit to any other file,
   or a Git that cannot recompute the merge, gets `INTEGRATION_REFUSED`. At the cap, `--closing` claims
   one uncounted round per set over the changes since the last candidate a round returned a verdict on.
8. `--base` resolving to the candidate HEAD is refused with exit 1 and leaves no state.
9. The `PENDING` refusal of `begin` names the file that holds the claim token, and the Recovery
   section says how to finish a claim whose token was lost.
10. `commands/review.md` says that an advisory review stores no round count, how to recount its
    own prompts in the thread log, and to report an unknown count when the log cannot tell. No new state is kept for advisory reviews.
11. The pane lists the five required-review states written last, by file time, a `+N older` line
    for the rest, and an approval with the short SHA of its commit. A long thread name is cut
    before the state is.

The usage line stays one line and keeps `--integration`, `--closing`, `check <thread>` and
`renew <thread> --by <who>`. The approval marker is unchanged.

## Milestones

1. [x] **Gate fixes that need no owner decision (1, 4, 5, 7, 8, 9).** First, because the later
   changes edit the same `review-state.sh`. Each has a test in
   `tests/review-contract-regression.sh` that failed on the previous scripts.
2. [x] **Pane (11).** Separate, because it is the TypeScript mod with its own test runner.
3. [x] **Owner decisions (2, 3, 6, 10).** After 1: sized renewals and the single contract build
   on the reworked `begin` and `renew`. Decided: a sized renewal comes back as an optional flag,
   the cap binds to the contract, the reviewer keeps a writable sandbox, advisory reviews keep
   no state.
4. [x] **Documents and the caller contract.** After the code, so they describe what runs.
5. [ ] **Gate and review.** `bash tests/run.sh` on macOS and on Ubuntu in CI, then a required
   review of this branch through the changed scripts.

## Not in scope

- Recognizing every way prose can point at a file. Reading a path by its shape, and searching
  the text for tracked names, were both tried and dropped: each review round found a spelling
  they misread. The definition in criterion 4 is closed on purpose; a spelling outside it is
  answered by one free retry, not by another rule. Of 74 real `REQUEST_CHANGES` replies whose
  trees still exist, all 74 cite a location under it, nine of them only in a sibling repository.
- A header or footer check inside the driver. Required rounds are dispatched through
  `dispatch.sh`, whose preflight runs before the paid call; a round that reached the driver
  another way is refused by `record`.
- A read-only sandbox for required rounds. Considered and declined by the owner: a reviewer's
  leftover file cost at most one round in 132.
- Carrying a used-up cap across a reset. `/thread-new` stays the owner-authorized way to start a
  new contract; its archive records the old one.
- Enforcement of the advisory limit.
