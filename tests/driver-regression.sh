#!/usr/bin/env bash
# Regression suite for scripts/codex-thread.sh. No real Codex — a stub `codex`
# on PATH emits a canned JSONL stream and writes the -o file.
# Usage: bash tests/driver-regression.sh   (exit 0 = all pass)
set -u
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

DRIVER="$(cd "$(dirname "$0")/.." && pwd)/plugins/cc-codex-triage/scripts/codex-thread.sh"
VERDICT="${DRIVER%codex-thread.sh}verdict.sh"
[[ -f "$DRIVER" ]] || { echo "driver not found: $DRIVER"; exit 1; }
[[ -x "$VERDICT" ]] || { echo "verdict parser not found: $VERDICT"; exit 1; }

T="$(mktemp -d "${TMPDIR:-/tmp}/cc-driver-test.XXXXXX")"
trap 'rm -rf "$T"' EXIT
export XDG_STATE_HOME="$T/user-state"
mkdir -p "$T/tmp"; export TMPDIR="$T/tmp"

# ── stub codex ──────────────────────────────────────────────────────────────
mkdir -p "$T/bin"
cat > "$T/bin/codex" <<'STUB'
#!/usr/bin/env bash
# Fake codex CLI for driver tests. Consumes stdin, writes the -o file, emits a
# thread.started JSONL line. FAKE_CODEX_SPACED=1 emits "key": "value" with a
# space after the colon (the formatting the old awk offsets silently broke on).
# FAKE_CODEX_SLEEP=<s>  sleep before replying (lease-lifecycle tests).
# FAKE_CODEX_HOLD=<s>   sleep after the first event, so a test can read a live stream.
# FAKE_CODEX_BIGERR=1   emit >64KB of stderr noise (diag-cap test).
# FAKE_CODEX_NOUUID=1   exit 0 but emit no recognizable session UUID.
# FAKE_CODEX_NOEOL=1    write the reply WITHOUT a trailing newline. The real CLI can
#                       do this, so the producer must not join it to the separator.
# `codex login status`: FAKE_CODEX_CONFIG_ERR=<detail> fails it the way an invalid config.toml does.
# FAKE_CODEX_EXEC_CONFIG_ERR=<detail> supplies a diagnostic for failed `codex exec`; with
# FAKE_CODEX_EXEC_CONFIG_HEADER=1 it is the two-line form: a header, then the detail; with
# FAKE_CODEX_EXEC_CONFIG_PLAIN=1 it is "Error: <detail>".
if [[ "${1:-}" == login ]]; then
  if [[ -n "${FAKE_CODEX_CONFIG_ERR:-}" ]]; then echo "Error loading configuration: $FAKE_CODEX_CONFIG_ERR" >&2; exit 1; fi
  echo "Logged in using ChatGPT"; exit 0
fi
out=""
prev=""
for a in "$@"; do
  [[ "$prev" == "-o" ]] && out="$a"
  prev="$a"
done
# record argv so tests can assert the driver forwarded flags to codex
printf '%s\0' "$@" > "${FAKE_CODEX_ARGV:-/dev/null}"
if [[ -n "${FAKE_CODEX_EXEC_CONFIG_ERR:-}" ]]; then
  if [[ -n "${FAKE_CODEX_EXEC_CONFIG_PLAIN:-}" ]]; then echo "Error: $FAKE_CODEX_EXEC_CONFIG_ERR" >&2
  elif [[ -n "${FAKE_CODEX_EXEC_CONFIG_HEADER:-}" ]]; then printf 'Error loading config.toml:\n%s\n' "$FAKE_CODEX_EXEC_CONFIG_ERR" >&2
  else echo "Error loading configuration: $FAKE_CODEX_EXEC_CONFIG_ERR" >&2; fi
  exit 1
fi
# FAKE_CODEX_ENVDUMP=<path>: record the environment codex was handed, so a test
# can assert what the driver did NOT pass on to it.
[[ -n "${FAKE_CODEX_ENVDUMP:-}" ]] && env > "$FAKE_CODEX_ENVDUMP"
# append one line per invocation so tests can COUNT dispatches (race tests)
[[ -n "${FAKE_CODEX_CALLS:-}" ]] && echo "$$" >> "$FAKE_CODEX_CALLS"
# The prompt is the whole point of a dispatch, so KEEP it when a test asks:
# discarding stdin unconditionally is what let a background-job stdin bug
# ("No prompt provided via stdin") pass 216 green tests and fail in production.
cat > "${FAKE_CODEX_STDIN:-/dev/null}"
# FAKE_CODEX_MUTATE=<path>: append to a tracked file mid-dispatch (strict-mode tests)
[[ -n "${FAKE_CODEX_MUTATE:-}" ]] && echo mutated >> "$FAKE_CODEX_MUTATE"
[[ "${FAKE_CODEX_SLEEP:-0}" != "0" ]] && sleep "$FAKE_CODEX_SLEEP"
if [[ "${FAKE_CODEX_BIGERR:-0}" == "1" ]]; then
  awk 'BEGIN{for(i=0;i<2000;i++)print "ERRPAD "i" 0123456789012345678901234567890123456789012345678901234567890123456789"}' >&2
fi
if [[ "${FAKE_CODEX_NOUUID:-0}" == "1" ]]; then
  echo '{"type":"thread.started","no_id_here":"nope"}'
elif [[ "${FAKE_CODEX_SPACED:-0}" == "1" ]]; then
  echo '{"type":"thread.started", "thread_id": "0a1b2c3d-1111-4222-8333-444455556666"}'
else
  echo '{"type":"thread.started","thread_id":"0a1b2c3d-1111-4222-8333-444455556666"}'
fi
[[ "${FAKE_CODEX_HOLD:-0}" != "0" ]] && sleep "$FAKE_CODEX_HOLD"
if [[ -n "$out" ]]; then
  if [[ "${FAKE_CODEX_NOEOL:-0}" == "1" ]]; then
    printf '%s' "${FAKE_CODEX_REPLY:-FAKE_REPLY}" > "$out"
  else
    echo "${FAKE_CODEX_REPLY:-FAKE_REPLY}" > "$out"
  fi
fi
exit "${FAKE_CODEX_EXIT:-0}"
STUB
chmod +x "$T/bin/codex"
export PATH="$T/bin:$PATH"
unset CLAUDE_PROJECT_DIR 2>/dev/null || true

# ── test repo ───────────────────────────────────────────────────────────────
REPO="$T/repo"
mkdir -p "$REPO" && cd "$REPO"
git init -q -b main . && git config user.email t@t.t && git config user.name t
echo x > f.txt && git add f.txt && git commit -qm init

SD=.git/cc-codex-triage/threads
UUID='0a1b2c3d-1111-4222-8333-444455556666'

run() { OUT="$(bash "$DRIVER" "$@" 2>"$T/err" <<< "ping")"; RC=$?; }
fresh() { run "$1" --reset-only; run "$@"; }
# Line immediately following the first exact match of $2 in newline-joined
# argv $1 — used to assert a flag's value is ADJACENT to it, not just present
# somewhere in argv.
next_after() { awk -v flag="$2" 'f{print; exit} $0==flag{f=1}' <<<"$1"; }

echo "== usage errors =="
run "" ; [[ "$RC" -eq 1 ]] && ok "empty thread name -> exit 1" || bad "empty thread name (rc=$RC)"
run 'bad/name'; [[ "$RC" -eq 1 ]] && ok "slash in thread name -> exit 1" || bad "slash thread (rc=$RC)"
run --oneshto t1; [[ "$RC" -eq 1 ]] && grep -q "unknown flag" "$T/err" && ok "mistyped flag rejected, not a thread name" || bad "mistyped flag (rc=$RC)"
run t1 --new; [[ "$RC" -eq 1 ]] && ok "a reset is its own call: there is no --new" || bad "--new accepted (rc=$RC)"
run t1 --oneshot --require-existing; [[ "$RC" -eq 1 ]] && ok "--oneshot --require-existing mutually exclusive" || bad "oneshot+require (rc=$RC)"

echo "== initial dispatch persists UUID, reply on stdout =="
run t1
[[ "$RC" -eq 0 && "$OUT" == "FAKE_REPLY" ]] && ok "reply echoed" || bad "reply (rc=$RC out=$OUT)"
[[ "$(cat "$SD/t1.id" 2>/dev/null)" == "$UUID" ]] && ok "UUID persisted" || bad "UUID not persisted"
[[ "$(cat "$SD/t1.rounds" 2>/dev/null)" == "1" ]] && ok "rounds=1" || bad "rounds wrong: $(cat "$SD/t1.rounds" 2>/dev/null)"

echo "== the prompt actually reaches codex on stdin (all three dispatch paths) =="
# Backgrounding codex so a TERM stays actionable silently cost it its stdin:
# POSIX assigns an async list's stdin to /dev/null, so codex saw an empty
# prompt and EVERY real dispatch failed — while the suite stayed green,
# because the stub discarded stdin instead of checking it. Each path builds
# its own herestring, so each is asserted separately.
stdin_reached() { # $1=label, $2..=driver args
  local label="$1"; shift
  local cap="$T/stdin-$label"
  rm -f "$cap"
  FAKE_CODEX_STDIN="$cap" bash "$DRIVER" "$@" >/dev/null 2>&1 <<< "PROMPT-$label"
  [[ "$(cat "$cap" 2>/dev/null)" == "PROMPT-$label" ]] \
    && ok "$label: codex received the prompt on stdin" \
    || bad "$label: codex stdin was '$(cat "$cap" 2>/dev/null)', expected PROMPT-$label"
}
stdin_reached resume t1                      # .id exists from the dispatch above
rm -rf "$SD"
stdin_reached initial t1
stdin_reached oneshot t1x --oneshot
rm -rf "$SD"; run t1 >/dev/null 2>&1         # restore the t1 thread for later tests

echo "== --reset-only clears one incarnation atomically without dispatch =="
printf 'candidate\n' > "$SD/t1.candidate"
printf 'state\n' > "$SD/t1.review-state"
printf 'approved\n' > "$SD/t1.approved"
FAKE_CODEX_CALLS="$T/reset-only.calls" run t1 --reset-only
[[ "$RC" -eq 0 && "$OUT" == "RESET thread t1" \
    && ! -e "$SD/t1.id" && ! -e "$SD/t1.rounds" && ! -e "$SD/t1.candidate" \
    && ! -e "$SD/t1.review-state" && ! -e "$SD/t1.approved" \
    && ! -e "$T/reset-only.calls" ]] \
  && ok "reset-only clears sidecars under the lease without a Codex call" \
  || bad "reset-only was incomplete or dispatched (rc=$RC out=$OUT)"
run t1-typo --reset-only
[[ "$RC" -eq 0 && "$OUT" == "no saved state for t1-typo; nothing was reset" ]] && ok "a name with no state is not reported as reset" || bad "reset of nothing rc=$RC out=$OUT"
run t1 >/dev/null 2>&1

echo "== corrupted .rounds does not kill the script after a paid dispatch =="
printf 'garbage\r\n' > "$SD/t1.rounds"
rm -f "$SD/t1.id"   # force initial mode so the stub runs (resume path would call codex exec resume)
run t1
[[ "$RC" -eq 0 && "$OUT" == "FAKE_REPLY" ]] && ok "reply survives corrupted .rounds" || bad "corrupted .rounds (rc=$RC out=$OUT)"
[[ "$(cat "$SD/t1.rounds")" == "1" ]] && ok "counter reset to 1" || bad "counter: $(cat "$SD/t1.rounds")"

echo "== leading-zero .rounds (octal trap) does not kill the script either =="
echo "08" > "$SD/t1.rounds"
run t1   # resume mode — .id exists from the previous dispatch
[[ "$RC" -eq 0 && "$OUT" == "FAKE_REPLY" ]] && ok "reply survives .rounds=08" || bad ".rounds=08 (rc=$RC out=$OUT)"
[[ "$(cat "$SD/t1.rounds")" == "1" ]] && ok "octal-trap counter reset to 1" || bad "counter: $(cat "$SD/t1.rounds")"

echo "== leading-zero log cap falls back to default instead of erroring =="
echo "prior" > "$SD/t1.log"
CC_CODEX_TRIAGE_LOG_CAP_BYTES=08 run t1
[[ "$RC" -eq 0 && "$OUT" == "FAKE_REPLY" ]] && ok "reply survives LOG_CAP=08" || bad "LOG_CAP=08 (rc=$RC out=$OUT)"
unset CC_CODEX_TRIAGE_LOG_CAP_BYTES

echo "== a reply with no trailing newline does not swallow the --- separator =="
# The Codex CLI can write a reply without a trailing newline. The driver logged it with
# `sed 's/^/  /'`, and BSD sed leaves an unterminated last line unterminated, so `echo "---"` landed
# ON it. When that line was the verdict the log ended `  APPROVE---`, and the required-review gate --
# which compares the line to `APPROVE` exactly -- read no verdict at all. Codex had approved; no
# machine could attribute it. Observed on a real pull request, not constructed here.
rm -f "$SD/noeol.log" "$SD/noeol.id" "$SD/noeol.rounds"
FAKE_CODEX_NOEOL=1 FAKE_CODEX_REPLY="the body
APPROVE" run noeol
[[ "$RC" -eq 0 ]] && ok "the dispatch itself succeeds" || bad "noeol dispatch rc=$RC"
LAST="$(tail -1 "$SD/noeol.log")"
[[ "$LAST" == "---" ]] && ok "the separator stands on its own line" || bad "last log line is '$LAST', not '---'"
grep -qx '  APPROVE' "$SD/noeol.log" \
  && ok "the verdict line is intact" || bad "no bare '  APPROVE' line: $(tail -3 "$SD/noeol.log" | tr '\n' '|')"

# And the delivery gate must actually read it. This calls the product parser;
# the regression cannot stay green by restating a second, drifting grammar.
if "$VERDICT" "$SD/noeol.log" >/dev/null; then
  ok "the strict required-review rule finds exactly one verdict, standing last"
else
  bad "the strict required-review rule still finds no attributable verdict"
fi

echo "== rotation moves the log aside and counts itself =="
# Review records cut their verdict window at a byte offset into the log.
# Rotation makes that offset point into unrelated content, so generations let
# the recorder reject a stale cut instead of attributing unrelated content.
rm -rf "$SD"
run rot >/dev/null 2>&1                       # create the thread
head -c 4000 /dev/zero | tr '\0' 'x' > "$SD/rot.log"
[[ ! -f "$SD/rot.log-gen" ]] && ok "no generation file before the first rotation" || bad "log-gen exists too early"
CC_CODEX_TRIAGE_LOG_CAP_BYTES=1000 run rot
[[ -f "$SD/rot.log.1" ]] && ok "the oversized log is moved aside" || bad "no rotation at the cap"
[[ "$(cat "$SD/rot.log-gen" 2>/dev/null)" == "1" ]] && ok "and the rotation is counted" || bad "generation not bumped: $(cat "$SD/rot.log-gen" 2>/dev/null)"
head -c 4000 /dev/zero | tr '\0' 'x' > "$SD/rot.log"
CC_CODEX_TRIAGE_LOG_CAP_BYTES=1000 run rot
[[ "$(cat "$SD/rot.log-gen" 2>/dev/null)" == "2" ]] && ok "each rotation advances it" || bad "second rotation: $(cat "$SD/rot.log-gen" 2>/dev/null)"
# A malformed counter must not abort the driver: this runs AFTER the paid call
# but BEFORE the reply is logged or printed, so an arithmetic error there loses
# a reply that was already bought. `08` is the octal trap the hook guards
# elsewhere; the 20-digit case wraps.
for BADGEN in '08' 'garbage' '99999999999999999999' ''; do
  printf '%s\n' "$BADGEN" > "$SD/rot.log-gen"
  head -c 4000 /dev/zero | tr '\0' 'x' > "$SD/rot.log"
  CC_CODEX_TRIAGE_LOG_CAP_BYTES=1000 run rot
  [[ "$RC" -eq 0 && "$OUT" == "FAKE_REPLY" ]] \
    && ok "counter [$BADGEN] does not cost the paid reply" || bad "counter [$BADGEN] lost the reply (rc=$RC out=[$OUT])"
  [[ "$(cat "$SD/rot.log-gen")" == "1" ]] \
    && ok "counter [$BADGEN] is treated as generation 0, advancing to 1" || bad "counter [$BADGEN] became $(cat "$SD/rot.log-gen")"
done
[[ -z "$(ls "$SD"/rot.log-gen.tmp 2>/dev/null)" ]] && ok "no counter temp left behind" || bad "counter temp leaked"
unset CC_CODEX_TRIAGE_LOG_CAP_BYTES
rm -rf "$SD"

echo "== UUID extraction tolerates spaces in codex JSON output =="
rm -rf "$SD"
FAKE_CODEX_SPACED=1 run t2
[[ "$(cat "$SD/t2.id" 2>/dev/null)" == "$UUID" ]] && ok "spaced JSON still persists the UUID" || bad "spaced JSON broke extraction: '$(cat "$SD/t2.id" 2>/dev/null)'"

echo "== --oneshot leaves no state =="
rm -rf "$SD"
run t3 --oneshot
[[ "$RC" -eq 0 && "$OUT" == "FAKE_REPLY" ]] && ok "oneshot reply" || bad "oneshot (rc=$RC)"
[[ ! -e "$SD" ]] && ok "no state dir created" || bad "state dir exists after oneshot"

echo "== --require-existing with no thread -> exit 6 =="
run t4 --require-existing
[[ "$RC" -eq 6 ]] && ok "exit 6" || bad "require-existing rc=$RC"

echo "== cwd anchor: dispatch from a subdir writes state at the repo root =="
rm -rf "$SD"
mkdir -p sub/deeper && cd sub/deeper
run t5
cd "$REPO"
[[ -f "$SD/t5.id" ]] && ok "state at repo root, not in subdir" || bad "state not at root"
[[ ! -e sub/deeper/.claude ]] && ok "no stray state dir in subdir" || bad "stray state dir in subdir"

echo "== codex failure -> exit 3, diagnostics saved =="
rm -rf "$SD"
FAKE_CODEX_EXIT=7 run t6
[[ "$RC" -eq 3 ]] && ok "exit 3 on codex failure" || bad "codex failure rc=$RC"
[[ -f "$SD/t6.last-error.jsonl" ]] && ok "diagnostics saved" || bad "no diagnostics file"

echo "== --model / --effort forwarded on initial dispatch =="
rm -rf "$SD"; export FAKE_CODEX_ARGV="$T/argv"
run t7 --model gpt-5.5 --effort high
argv="$(tr '\0' '\n' < "$T/argv")"
grep -qx -- '-m' <<<"$argv" && grep -qx 'gpt-5.5' <<<"$argv" && ok "--model -> -m gpt-5.5" || bad "--model not forwarded"
grep -qx 'model_reasoning_effort=high' <<<"$argv" && ok "--effort -> -c model_reasoning_effort=high" || bad "--effort not forwarded"

echo "== --read-only is a driver flag, not an environment-prefix convention =="
rm -rf "$SD"
FAKE_CODEX_ARGV="$T/read-initial.argv" run tro --read-only
read_initial="$(tr '\0' '\n' < "$T/read-initial.argv")"
[[ "$(next_after "$read_initial" '-s')" == read-only ]] \
  && ok "--read-only forwards an adjacent -s read-only on initial dispatch" \
  || bad "initial --read-only was not forwarded: $read_initial"
FAKE_CODEX_ARGV="$T/read-resume.argv" run tro --read-only
read_resume="$(tr '\0' '\n' < "$T/read-resume.argv")"
[[ "$(next_after "$read_resume" '-s')" == read-only ]] \
  && ok "resume explicitly reapplies the read-only sandbox" \
  || bad "resume --read-only was not forwarded: $read_resume"
FAKE_CODEX_ARGV="$T/read-oneshot.argv" run tro-shot --read-only --oneshot
read_oneshot="$(tr '\0' '\n' < "$T/read-oneshot.argv")"
[[ "$(next_after "$read_oneshot" '-s')" == read-only ]] \
  && ok "--read-only also reaches a one-shot dispatch" \
  || bad "oneshot --read-only was not forwarded: $read_oneshot"

echo "== --write applies to one thread message only =="
rm -rf "$SD"
sb_argv() { : > "$T/sb.argv"; FAKE_CODEX_ARGV="$T/sb.argv" run "$@"; [[ "$RC" == 0 ]] || return 1; tr '\0' '\n' < "$T/sb.argv"; }
A="$(sb_argv sb --write)"
[[ "$(next_after "$A" '-s')" == workspace-write ]] && ok "explicit edit" || bad "edit argv: $A"
A="$(sb_argv sb --require-existing)"
[[ "$(next_after "$A" '-s')" == read-only ]] && ok "reply drops write access" || bad "reply argv: $A"
A="$(sb_argv sb --write)"
[[ "$(next_after "$A" '-s')" == workspace-write ]] && ok "explicit resumed edit" || bad "resume argv: $A"
A="$(sb_argv sb)"
[[ "$(next_after "$A" '-s')" == read-only ]] && ok "ordinary resume is read-only" || bad "resume argv: $A"
A="$(sb_argv sb --write --oneshot)"
[[ "$(next_after "$A" '-s')" == workspace-write ]] && ok "explicit ephemeral edit" || bad "oneshot argv: $A"
for conflict in --read-only --require-existing --search --reset-only; do
  run sb --write "$conflict"
  [[ "$RC" -eq 1 ]] && ok "write rejects $conflict" || bad "write with $conflict rc=$RC"
done
printf 'status=PENDING\n' > "$SD/reserved.review-state"
run reserved --write
[[ "$RC" -eq 10 ]] && ok "pending review refuses write" || bad "write on required thread rc=$RC"

echo "== a writable dispatch never replays an uncertain launch =="
WRAPPER="${DRIVER%codex-thread.sh}dispatch.sh"
# Exercise the actual recipe, including dispatch.sh's detached child.
recipe="$(awk '/^   ```bash/{body=1;next} body && /```/{exit} body' "${WRAPPER%/scripts/dispatch.sh}/commands/thread.md")"
for access in read-only workspace-write; do
  call="$recipe"
  if [[ "$access" == workspace-write ]]; then
    call="$(sed '/dispatch.sh"/s/"\$THREAD"/"$THREAD" --write/' <<<"$recipe")"
  fi
  OUT="$(CLAUDE_PLUGIN_ROOT="${WRAPPER%/scripts/dispatch.sh}" THREAD=sample WRITE=0 ONESHOT="" PROMPT=test \
    FAKE_CODEX_ARGV="$T/$access.argv" bash -c "$call" 2>"$T/err")"; RC=$?
  A="$(tr '\0' '\n' < "$T/$access.argv")"
  [[ "$RC" -eq 0 && "$(next_after "$A" -s)" = "$access" ]] \
    && ok "detached recipe selects $access" || bad "detached recipe $access rc=$RC argv=$A"
done
mkdir -p "$T/no-ready"
cat > "$T/no-ready/cat" <<'SHIM'
#!/bin/bash
case "${1:-}" in *.ready.*) exit 1 ;; esac
exec /bin/cat "$@"
SHIM
chmod +x "$T/no-ready/cat"
OUT="$(PATH="$T/no-ready:$PATH" FAKE_CODEX_MUTATE="$T/edits" bash "$WRAPPER" author --write <<<edit 2>"$T/err")"; RC=$?
[[ "$RC" -eq 21 && "$(wc -l < "$T/edits")" -eq 1 ]] && ok "unknown launch wrote once" || bad "edits rc=$RC count=$(wc -l < "$T/edits")"
# An option value named --write does not enable editing.
OUT="$(PATH="$T/no-ready:$PATH" bash "$WRAPPER" label --topic --write <<<read 2>"$T/err")"; RC=$?
[[ "$RC" -eq 0 && "$OUT" = FAKE_REPLY ]] && ok "label is not a write flag" || bad "label rc=$RC"
git commit --allow-empty -qm candidate
bash "${DRIVER%codex-thread.sh}review-state.sh" begin author --base HEAD^ --spec f.txt > "$T/begin" 2>&1; RC=$?
[[ "$RC" -eq 10 ]] && grep -q ADVISORY_THREAD "$T/begin" && ok "a writer cannot approve its edits" || bad "writer began review rc=$RC"
# Simulate begin after it has checked for a live dispatch but before it publishes the claim.
mkdir "$SD/starting.review-lock"
printf '%s\n' "$$" > "$SD/starting.review-lock/owner"
run starting --write
[[ "$RC" -eq 10 && ! -e "$SD/starting.edited" && ! -e "$SD/starting.id" ]] \
  && ok "edit refuses an in-progress claim" || bad "edit raced a claim rc=$RC"
rm "$SD/starting.review-lock/owner"
rmdir "$SD/starting.review-lock"
run broken
for invalid in bad-id ''; do
  printf '%s' "$invalid" > "$SD/broken.id"
  run broken --write
  [[ "$RC" -eq 6 && -e "$SD/broken.id" && "$(cat "$SD/broken.id")" = "$invalid" ]] && ok "write refuses invalid saved session" || bad "write with invalid id rc=$RC"
done
run author --reset-only
[[ "$RC" -eq 0 && ! -e "$SD/author.edited" ]] && ok "reset retires author state" || bad "author state survived reset"

echo "== Codex, not the driver, knows the effort levels =="
run t7 --effort max; [[ "$RC" -eq 0 ]] && ok "a level the driver has never heard of is forwarded" || bad "effort max rc=$RC"
run t7 --effort 'high"'; [[ "$RC" -eq 1 ]] && ok "a value that is not a word -> exit 1" || bad "bad effort rc=$RC"

echo "== explicit model/effort/sandbox controls apply on resume =="
rm -rf "$SD"; run t10                       # initial creates .id
FAKE_CODEX_ARGV="$T/argv2" run t10 --model gpt-5.5
argv2="$(tr '\0' '\n' < "$T/argv2")"
grep -qx 'gpt-5.5' <<<"$argv2" && ok "model forwarded on resume" || bad "model missing on resume"
grep -qi 'ignored on resume' "$T/err" && bad "model incorrectly ignored" || ok "model override honored"
FAKE_CODEX_ARGV="$T/argv2b" run t10 --effort high
argv2b="$(tr '\0' '\n' < "$T/argv2b")"
grep -qx 'model_reasoning_effort=high' <<<"$argv2b" && ok "effort forwarded on resume" || bad "effort missing on resume"
grep -qi 'ignored on resume' "$T/err" && bad "effort incorrectly ignored" || ok "effort override honored"
unset FAKE_CODEX_ARGV

echo "== persistent dispatch from a standalone directory =="
mkdir -p "$T/norepo"
NOREPO="$(cd "$T/norepo" && pwd)"   # canonicalized: the driver reports bash's normalized $PWD
cd "$NOREPO"
run a1
[[ "$RC" -eq 0 ]] && ok "non-repo cwd dispatches" || bad "non-repo cwd rc=$RC"
[[ -d "$XDG_STATE_HOME/cc-codex-triage/contexts" ]] && ok "standalone state is outside the working directory" || bad "standalone state missing"
[[ ! -e "$NOREPO/.claude" ]] && ok "no .claude created in non-repo dir" || bad ".claude created in non-repo dir"
cd "$REPO"

echo "== CLAUDE_PROJECT_DIR -> existing standalone directory =="
export CLAUDE_PROJECT_DIR="$NOREPO"
run a2
unset CLAUDE_PROJECT_DIR
[[ "$RC" -eq 0 ]] && ok "env candidate standalone dispatches" || bad "env standalone rc=$RC"
[[ -z "$(ls -A "$NOREPO")" ]] && ok "nothing written to the candidate dir" || bad "candidate dir not empty: $(ls -A "$NOREPO")"

echo "== exit 7: CLAUDE_PROJECT_DIR -> nonexistent path =="
export CLAUDE_PROJECT_DIR="$T/does-not-exist"
run a3
unset CLAUDE_PROJECT_DIR
[[ "$RC" -eq 7 ]] && ok "env candidate nonexistent -> exit 7" || bad "env nonexistent rc=$RC"

echo "== CLAUDE_PROJECT_DIR -> repo SUBDIR resolves state to the repo root =="
rm -rf "$SD"; mkdir -p "$REPO/sub/deeper"
cd "$T"
export CLAUDE_PROJECT_DIR="$REPO/sub/deeper"
run a4
unset CLAUDE_PROJECT_DIR
cd "$REPO"
[[ "$RC" -eq 0 && -f "$SD/a4.id" ]] && ok "state anchored at repo root from subdir candidate" || bad "subdir candidate (rc=$RC)"
[[ ! -e "$REPO/sub/deeper/.claude" ]] && ok "no split state under the subdir" || bad "state split into subdir"

echo "== --oneshot from a non-repo dir still dispatches, keeps no state =="
cd "$NOREPO"
run a5 --oneshot
cd "$REPO"
[[ "$RC" -eq 0 && "$OUT" == "FAKE_REPLY" ]] && ok "oneshot works outside a repo" || bad "oneshot non-repo (rc=$RC out=$OUT)"
[[ ! -e "$NOREPO/.claude" ]] && ok "no state dir created by oneshot" || bad "state dir created by oneshot"

echo "== failure diag is capped to the last 64KB =="
rm -rf "$SD"
FAKE_CODEX_EXIT=7 FAKE_CODEX_BIGERR=1 run a6
[[ "$RC" -eq 3 ]] && ok "oversized-stderr failure -> exit 3" || bad "bigerr rc=$RC"
SZ="$(wc -c < "$SD/a6.last-error.jsonl" 2>/dev/null | tr -d ' ')"
[[ -n "$SZ" && "$SZ" -gt 0 && "$SZ" -le 65536 ]] && ok "diag capped ($SZ bytes <= 65536)" || bad "diag size: ${SZ:-missing}"

echo "== a Codex configuration error is printed on a failed dispatch =="
rm -rf "$SD"
CFG_DETAIL="$REPO/.codex/config.toml:1:1: invalid transport"
FAKE_CODEX_EXEC_CONFIG_ERR="$CFG_DETAIL" run cfg1
[[ "$RC" -eq 3 && "$(cat "$T/err")" == *"Error loading configuration: $CFG_DETAIL"* ]] \
  && ok "the failed dispatch prints Codex's config error with the file path" || bad "config error not printed (rc=$RC err=$(cat "$T/err"))"
FAKE_CODEX_EXEC_CONFIG_HEADER=1 FAKE_CODEX_EXEC_CONFIG_ERR="$REPO/.codex/config.toml: expected a value" run cfg3
[[ "$RC" -eq 3 && "$(cat "$T/err")" == *"Error loading config.toml:"*"$REPO/.codex/config.toml: expected a value"* ]] \
  && ok "the two-line Codex error header and its location line are printed" || bad "two-line config error not printed (rc=$RC err=$(cat "$T/err"))"
FAKE_CODEX_EXEC_CONFIG_PLAIN=1 FAKE_CODEX_EXEC_CONFIG_ERR="config defines permission profiles but no default_permissions" run cfg4
[[ "$RC" -eq 3 && "$(cat "$T/err")" == *"Error: config defines permission profiles"* ]] \
  && ok "a plain 'Error:' config message is printed" || bad "plain config error not printed (rc=$RC err=$(cat "$T/err"))"
FAKE_CODEX_EXEC_CONFIG_PLAIN=1 FAKE_CODEX_EXEC_CONFIG_ERR="Incorrect API key provided: sk-proj-abcdefghijklmnop" run cfg5
[[ "$RC" -eq 3 && "$(cat "$T/err")" == *"Incorrect API key provided: sk-proj…[redacted]"* ]] \
  && ok "a key in that line is masked" || bad "unmasked error line (rc=$RC err=$(cat "$T/err"))"
FAKE_CODEX_EXIT=1 FAKE_CODEX_CONFIG_ERR="$CFG_DETAIL" run cfg2
[[ "$RC" -eq 3 && "$(cat "$T/err")" != *"Error loading configuration"* ]] \
  && ok "an exec failure is not blamed on a config that only login status rejects" || bad "generic failure misattributed (rc=$RC)"

echo "== success removes the previous last-error diag =="
FAKE_CODEX_EXIT=7 run a7
[[ -f "$SD/a7.last-error.jsonl" ]] && ok "failure stored a diag" || bad "no diag after failure"
run a7
[[ "$RC" -eq 0 && ! -e "$SD/a7.last-error.jsonl" ]] && ok "diag removed on next success" || bad "stale diag survived success (rc=$RC)"

echo "== exit 0 without a UUID writes a FRESH diag (deletion precedes extraction) =="
rm -rf "$SD"; mkdir -p "$SD"
printf 'STALE_DIAG\n' > "$SD/a8.last-error.jsonl"
FAKE_CODEX_NOUUID=1 run a8
[[ "$RC" -eq 0 ]] && ok "no-UUID dispatch still exits 0" || bad "no-uuid rc=$RC"
[[ -f "$SD/a8.last-error.jsonl" ]] && ok "fresh diag exists after the dispatch" || bad "diag missing — deletion ran after extraction"
grep -q 'no_id_here' "$SD/a8.last-error.jsonl" 2>/dev/null && ok "diag holds the fresh stream, not the stale one" || bad "diag content stale"
[[ ! -e "$SD/a8.id" ]] && ok "no .id persisted without a UUID" || bad ".id persisted without UUID"
# The dispatch was PAID FOR, so the reply and its audit record must survive the
# thread failing to persist. Asserting only "exit 0 + a diag exists" let a
# regression through where the log header expanded an unset ROUND under `set
# -u`: the script died after the paid call, leaving a zero-byte log and no
# reply on stdout — while still exiting 0.
[[ "$OUT" == "FAKE_REPLY" ]] && ok "the paid reply still reaches stdout" || bad "reply lost on the no-UUID path (out='$OUT')"
[[ -s "$SD/a8.log" ]] && ok "audit record written despite no .id" || bad "log is empty/missing on the no-UUID path"
grep -q 'round=0' "$SD/a8.log" 2>/dev/null && ok "logged as round=0 (paid, but belongs to no resumable thread)" || bad "round marker: $(sed -n 1p "$SD/a8.log" 2>/dev/null)"
grep -q '^  FAKE_REPLY$' "$SD/a8.log" 2>/dev/null && ok "the reply body is in the audit record" || bad "reply body missing from the log"
FAKE_CODEX_NOUUID=1 run a8 --write --model m-lost
for call in fresh resume; do
  FAKE_CODEX_ARGV="$T/a8.argv" run a8
  A="$(tr '\0' '\n' < "$T/a8.argv")"
  [[ "$RC" -eq 0 && "$(next_after "$A" -s)" == read-only && "$A" != *m-lost* ]] \
    && ok "$call does not inherit a lost session's model or write access" || bad "$call after a lost session: $A"
done

echo "== lease: .active holds the dispatching PID during dispatch, gone after =="
rm -rf "$SD"
FAKE_CODEX_SLEEP=1 FAKE_CODEX_HOLD=3 bash "$DRIVER" a9 <<< "ping" > "$T/a9.out" 2>&1 &
DRV=$!
i=0; while [[ ! -f "$SD/a9.active" && $i -lt 40 ]]; do sleep 0.1; i=$((i+1)); done
[[ -f "$SD/a9.active" ]] && ok "lease appeared during dispatch" || bad "lease never appeared"
[[ "$(cat "$SD/a9.active" 2>/dev/null)" == "$DRV" ]] && ok "lease holds the dispatching PID" || bad "lease pid: '$(cat "$SD/a9.active" 2>/dev/null)' expected $DRV"
i=0; while [[ ! -f "$SD/a9.stream" && $i -lt 40 ]]; do sleep 0.1; i=$((i+1)); done
STREAM_PATH="$(sed -n 's/^path=//p' "$SD/a9.stream" 2>/dev/null)"
[[ "$(sed -n 's/^pid=//p' "$SD/a9.stream" 2>/dev/null)" == "$DRV" ]] && ok "stream pointer is tagged with the dispatching PID" || bad "stream pointer: '$(cat "$SD/a9.stream" 2>/dev/null)'"
i=0; while ! grep -q '"thread.started"' "$STREAM_PATH" 2>/dev/null && [[ $i -lt 40 ]]; do sleep 0.1; i=$((i+1)); done
grep -q '"thread.started"' "$STREAM_PATH" 2>/dev/null && ok "stream pointer names the live Codex JSONL" || bad "stream path '$STREAM_PATH' holds no Codex event"
wait "$DRV"; RC=$?
[[ "$RC" -eq 0 && ! -e "$SD/a9.active" ]] && ok "lease removed after successful exit" || bad "lease left after success (rc=$RC)"
[[ ! -e "$SD/a9.stream" && ! -e "$STREAM_PATH" ]] && ok "stream pointer and its stream removed with the lease" || bad "stream pointer or stream left after success"
FAKE_CODEX_EXIT=7 run a9b
[[ "$RC" -eq 3 && ! -e "$SD/a9b.active" ]] && ok "lease removed after failed exit" || bad "lease left after failure (rc=$RC)"
[[ ! -e "$SD/a9b.stream" ]] && ok "stream pointer removed after failed exit" || bad "stream pointer left after failure"

echo "== lease removal is ownership-checked: a foreign lease survives =="
rm -rf "$SD"
FAKE_CODEX_SLEEP=2 bash "$DRIVER" a10 <<< "ping" > "$T/a10.out" 2>&1 &
DRV=$!
i=0; while [[ ! -f "$SD/a10.active" && $i -lt 40 ]]; do sleep 0.1; i=$((i+1)); done
# Simulate a takeover after the owner is presumed dead (a LIVE second dispatch
# is refused with exit 10 now, so an overwrite can only follow a dead owner).
printf '%s' "99999999" > "$SD/a10.active"
wait "$DRV"
[[ -f "$SD/a10.active" && "$(cat "$SD/a10.active")" == "99999999" ]] && ok "foreign lease NOT removed by the earlier owner" || bad "foreign lease removed or altered"
rm -f "$SD/a10.active"

echo "== exclusive lease: live foreign lease refuses the dispatch (exit 10) =="
rm -rf "$SD"; mkdir -p "$SD"
sleep 30 & FL=$!
printf '%s' "$FL" > "$SD/b1.active"
export FAKE_CODEX_ARGV="$T/b1argv"; rm -f "$T/b1argv"
run b1
[[ "$RC" -eq 10 ]] && ok "busy thread -> exit 10" || bad "busy rc=$RC err=$(cat "$T/err")"
grep -q "busy (active dispatch pid=$FL)" "$T/err" && ok "busy message names the owning pid" || bad "busy message: $(cat "$T/err")"
[[ "$(cat "$SD/b1.active" 2>/dev/null)" == "$FL" ]] && ok "foreign lease untouched by the refusal" || bad "lease touched: '$(cat "$SD/b1.active" 2>/dev/null)'"
[[ ! -e "$T/b1argv" ]] && ok "stub codex never ran for the refused dispatch" || bad "dispatch ran despite the live lease"
[[ ! -f "$SD/b1.log" ]] && ok "no thread state written by the refused dispatch" || bad "refused dispatch wrote thread state"
[[ ! -e "$SD/b1.stream" ]] && ok "refused dispatch publishes no stream pointer" || bad "refused dispatch wrote a stream pointer"
run b1 --detach
[[ "$RC" -eq 10 ]] && ok "busy thread -> exit 10 on --detach too (launcher pre-check)" || bad "detach busy rc=$RC err=$(cat "$T/err")"
kill "$FL" 2>/dev/null; wait "$FL" 2>/dev/null
unset FAKE_CODEX_ARGV

echo "== exclusive lease: dead-PID lease is overwritten, dispatch proceeds =="
sleep 0 & DP=$!; wait "$DP" 2>/dev/null
printf '%s' "$DP" > "$SD/b2.active"
FAKE_CODEX_SLEEP=2 bash "$DRIVER" b2 <<< "ping" > "$T/b2.out" 2>&1 &
DRV=$!
i=0; while [[ "$(cat "$SD/b2.active" 2>/dev/null)" != "$DRV" && $i -lt 40 ]]; do sleep 0.1; i=$((i+1)); done
[[ "$(cat "$SD/b2.active" 2>/dev/null)" == "$DRV" ]] && ok "dead lease replaced by the new owner's PID" || bad "dead lease not replaced: '$(cat "$SD/b2.active" 2>/dev/null)'"
wait "$DRV"; RC=$?
[[ "$RC" -eq 0 && ! -e "$SD/b2.active" ]] && ok "dispatch proceeded over the dead lease and released it" || bad "dead-lease dispatch rc=$RC"

echo "== lease acquisition refuses a directory <thread>.active =="
mkdir -p "$SD/c1.active"
export FAKE_CODEX_ARGV="$T/c1argv"; rm -f "$T/c1argv"
run c1
[[ "$RC" -eq 10 ]] && ok "directory lease -> exit 10" || bad "dir-lease rc=$RC err=$(cat "$T/err")"
grep -q 'not a regular file' "$T/err" && ok "clear error names the non-regular lease" || bad "dir-lease message: $(cat "$T/err")"
[[ ! -e "$T/c1argv" ]] && ok "no dispatch happened (stub never ran)" || bad "dispatch ran despite the directory lease"
[[ -d "$SD/c1.active" && -z "$(ls -A "$SD/c1.active" 2>/dev/null)" ]] && ok "directory lease left in place, nothing moved inside it" || bad "directory lease altered: $(ls -A "$SD/c1.active" 2>/dev/null)"
[[ -z "$(ls "$SD"/c1.active.tmp.* 2>/dev/null)" ]] && ok "no lease tmp left behind" || bad "lease tmp leaked: $(ls "$SD"/c1.active.tmp.* 2>/dev/null)"
unset FAKE_CODEX_ARGV
rm -rf "$SD/c1.active"

echo "== lease tmp never left behind (success + injected failure) =="
rm -rf "$SD"
run c2
[[ "$RC" -eq 0 ]] && ok "baseline success dispatch" || bad "c2 rc=$RC"
[[ -z "$(ls "$SD"/c2.active.tmp.* 2>/dev/null)" ]] && ok "no lease tmp after success" || bad "lease tmp left after success"
FAKE_CODEX_EXIT=7 run c3
[[ "$RC" -eq 3 ]] && ok "injected failure dispatch" || bad "c3 rc=$RC"
[[ -z "$(ls "$SD"/c3.active.tmp.* 2>/dev/null)" ]] && ok "no lease tmp after failure" || bad "lease tmp left after failure"

echo "== --detach --oneshot mutually exclusive =="
run d0 --detach --oneshot
[[ "$RC" -eq 1 ]] && ok "detach+oneshot -> exit 1" || bad "detach+oneshot rc=$RC"

echo "== detach: handshake, child-owned lease, reply lands, tmpfiles gone =="
rm -rf "$SD"
mkdir -p "$T/dtmp1"
TMPDIR="$T/dtmp1" FAKE_CODEX_SLEEP=2 run d1 --detach
[[ "$RC" -eq 0 ]] && ok "parent returns 0 after the handshake" || bad "detach parent rc=$RC err=$(cat "$T/err")"
grep -q '^DETACHED pid=' <<<"$OUT" && grep -q 'output=d1.detach-output' <<<"$OUT" && ok "DETACHED line names pid + sidecar" || bad "DETACHED line wrong: $OUT"
DCHILD="$(sed -n 's/^DETACHED pid=\([0-9]*\).*/\1/p' <<<"$OUT")"
# The parent has exited but the child still sleeps inside the stub: the lease
# must hold the CHILD's PID (the launcher acquired none).
[[ -f "$SD/d1.active" && "$(cat "$SD/d1.active" 2>/dev/null)" == "$DCHILD" ]] && ok "lease holds the CHILD's PID while it dispatches" || bad "lease: '$(cat "$SD/d1.active" 2>/dev/null)' expected child $DCHILD"
i=0; while ! grep -q FAKE_REPLY "$SD/d1.log" 2>/dev/null && [[ $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
grep -q FAKE_REPLY "$SD/d1.log" 2>/dev/null && ok "reply landed in the thread log" || bad "reply never landed"
i=0; while [[ -e "$SD/d1.active" && $i -lt 50 ]]; do sleep 0.1; i=$((i+1)); done
[[ ! -e "$SD/d1.active" ]] && ok "lease released after the child finished" || bad "lease still present after completion"
[[ "$(cat "$SD/d1.rounds" 2>/dev/null)" == "1" ]] && ok "rounds bumped exactly once" || bad "rounds: $(cat "$SD/d1.rounds" 2>/dev/null)"
[[ -f "$SD/d1.detach-output" ]] && ok "sidecar exists" || bad "no sidecar"
i=0; while [[ -n "$(ls -A "$T/dtmp1" 2>/dev/null)" && $i -lt 50 ]]; do sleep 0.1; i=$((i+1)); done
[[ -z "$(ls -A "$T/dtmp1" 2>/dev/null)" ]] && ok "prompt + ready tmpfiles gone" || bad "orphan tmpfiles: $(ls -A "$T/dtmp1")"

echo "== detach: dispatch survives a group-kill of the launcher's session =="
rm -rf "$SD"
cat > "$T/wrap.sh" <<WRAP
#!/usr/bin/env bash
export FAKE_CODEX_SLEEP=3
bash "$DRIVER" d2 --detach <<< "ping" > "$T/d2.out" 2>&1
echo \$? > "$T/d2.rc"
sleep 30
WRAP
chmod +x "$T/wrap.sh"
# The wrapper itself is session-isolated (same setsid/python trick) so this
# harness is NOT in the process group we are about to kill.
if command -v setsid >/dev/null 2>&1; then
  setsid bash "$T/wrap.sh" >/dev/null 2>&1 &
else
  python3 -c 'import os,sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' bash "$T/wrap.sh" >/dev/null 2>&1 &
fi
WPID=$!
disown   # drop the wrapper from the job table — its kill below is deliberate
i=0; while [[ ! -s "$T/d2.rc" && $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
[[ "$(cat "$T/d2.rc" 2>/dev/null)" == "0" ]] && ok "detach parent exited 0 inside the wrapper" || bad "wrapper parent rc: '$(cat "$T/d2.rc" 2>/dev/null)' out: $(cat "$T/d2.out" 2>/dev/null)"
kill -TERM -"$WPID" 2>/dev/null || true
i=0; while ! grep -q FAKE_REPLY "$SD/d2.log" 2>/dev/null && [[ $i -lt 150 ]]; do sleep 0.1; i=$((i+1)); done
grep -q FAKE_REPLY "$SD/d2.log" 2>/dev/null && ok "reply landed despite the wrapper-pgid kill" || bad "reply lost after group kill"

echo "== --topic labels a new thread, is never overwritten, and a reset clears it =="
rm -rf "$SD"
run tl --topic "auth rewrite, session store"
[[ "$(cat "$SD/tl.topic" 2>/dev/null)" == "auth rewrite, session store" ]] && ok "topic written on creation" || bad "topic not written: $(cat "$SD/tl.topic" 2>/dev/null)"
run tl --topic "something else entirely"
[[ "$(cat "$SD/tl.topic" 2>/dev/null)" == "auth rewrite, session store" ]] && ok "a later dispatch does not rewrite it" || bad "topic overwritten on resume"
fresh tl --topic "fresh subject"
[[ "$(cat "$SD/tl.topic" 2>/dev/null)" == "fresh subject" ]] && ok "a reset clears it so the thread can be relabelled" || bad "the reset kept the topic"
# A newline or tab in the label would break the one-record-per-line TSV index.
run tl2 --topic "$(printf 'line one\nline two\tand a tab')"
[[ "$(wc -l < "$SD/tl2.topic" | tr -d ' ')" == "1" ]] && ok "multi-line topic collapsed to one line" || bad "topic is not one line"
# Exactly one trailing newline, on BSD and GNU alike. An earlier version built
# the line with `cut`, which terminates its output with a newline on GNU but
# not on BSD, so a separate printf produced TWO lines on Linux only — i.e. a
# green suite on macOS and a red one on the other supported platform.
# Byte-exact: an earlier version of this assertion piped od through `tr -s ' '`
# and then looked for a two-space pattern that squeezing had already removed —
# it returned 0 for a one-line AND a two-line file, so it could not fail.
TL2_BYTES="$(od -An -tx1 "$SD/tl2.topic" | tr -d ' \n')"
[[ "$TL2_BYTES" == *0a ]] && [[ "$TL2_BYTES" != *0a0a ]] \
  && ok "exactly one trailing newline (no BSD/GNU divergence)" || bad "trailing bytes wrong: ...${TL2_BYTES: -8}"
printf '%s' "$(cat "$SD/tl2.topic")" | grep -q "$(printf '\t')" \
  && bad "tab survived into the label" || ok "tabs stripped (TSV index stays parseable)"
# A label longer than the cap must still be one line, not one-plus-a-blank.
LONG=""; i=0; while [ "$i" -lt 40 ]; do LONG="${LONG}yyyyyyyyyy"; i=$((i+1)); done   # 400 chars, no python needed
run tl4 --topic "$LONG"
[[ "$(wc -l < "$SD/tl4.topic" | tr -d ' ')" == "1" ]] && ok "over-long topic stays one line" || bad "over-long topic split"
# --oneshot keeps no state at all, topic included.
rm -f "$SD/tl3.topic"; run tl3 --oneshot --topic "throwaway"
[[ ! -e "$SD/tl3.topic" ]] && ok "--oneshot writes no topic" || bad "oneshot left a topic file"
# tl was relabelled above, so assert against its CURRENT label.
IDX="$(bash "$(dirname "$DRIVER")/thread-index.sh" --tsv 2>/dev/null)"
printf '%s' "$IDX" | grep -q "^tl$(printf '\t')fresh subject" && ok "thread-index lists the label" || bad "thread-index did not surface the topic: $(printf '%s' "$IDX" | head -3)"
# A dispatch that FAILS must not leave a label: the never-overwrite rule would
# then pin the wrong subject on the thread a later successful run creates.
rm -rf "$SD"
FAKE_CODEX_EXIT=3 run tl5 --topic "label from a run that failed" || true
[[ ! -e "$SD/tl5.topic" ]] && ok "a failed dispatch writes no label" || bad "failed dispatch left a label: $(cat "$SD/tl5.topic")"
run tl5 --topic "the real subject"
[[ "$(cat "$SD/tl5.topic" 2>/dev/null)" == "the real subject" ]] && ok "the successful retry sets the label" || bad "retry label wrong: $(cat "$SD/tl5.topic" 2>/dev/null)"

echo "== dispatch.sh: short answers in-turn, long ones hand off alive =="
# Detach is about PROCESS SURVIVAL, not response delivery. Separating the two
# keeps the short case identical to a direct call while removing the cliff that
# killed two dispatches in one session.
DISPATCH="$(dirname "$DRIVER")/dispatch.sh"
rm -rf "$SD"
# stdout is compared EXACTLY, and stderr is captured separately. Grepping the
# two streams merged accepted any amount of surrounding chatter — which is what
# it was doing while the watcher printed a `DONE:` banner ahead of the reply,
# enough to corrupt a caller that consumes the reply as structured output.
OUT="$(cd "$REPO" && printf 'hi' | bash "$DISPATCH" d-short 2>"$T/derr")"; rc=$?
[[ "$rc" -eq 0 ]] && ok "a short dispatch returns in-turn with the driver's own status" || bad "short dispatch rc=$rc"
[[ "$OUT" == "FAKE_REPLY" ]] && ok "and stdout is byte-identical to the reply" || bad "stdout polluted: [$OUT]"
[[ -s "$SD/d-short.id" ]] && ok "and the thread persists exactly as a direct call" || bad "no thread state after dispatch.sh"
# The same reply as JSON must survive the trip as parseable JSON.
rm -rf "$SD"
JOUT="$(cd "$REPO" && FAKE_CODEX_REPLY='{"verdict":"APPROVE","findings":[]}' bash "$DISPATCH" d-json <<< "hi" 2>/dev/null)"
if command -v jq >/dev/null 2>&1; then
  printf '%s' "$JOUT" | jq -e '.verdict == "APPROVE"' >/dev/null 2>&1 \
    && ok "a JSON reply survives the wrapper intact (jq parses it)" || bad "JSON reply not parseable: [$JOUT]"
else
  [[ "$JOUT" == '{"verdict":"APPROVE","findings":[]}' ]] \
    && ok "a JSON reply survives the wrapper intact (byte compare; jq absent)" || bad "JSON reply altered: [$JOUT]"
fi

# Each worker failure class must survive as ITSELF. Collapsing them into 1 cost
# the caller the difference between "resume this thread" and "inspect the tree".
rm -rf "$SD"
printf 'seed' | bash "$DISPATCH" d-fail >/dev/null 2>&1          # create the thread
FAKE_CODEX_EXIT=1 bash "$DISPATCH" d-fail <<< "hi" >/dev/null 2>&1; rc=$?
[[ "$rc" -eq 4 ]] && ok "a resume failure reaches the caller as 4, not 1" || bad "resume failure collapsed to rc=$rc"
FAKE_CODEX_EXIT=1 bash "$DISPATCH" d-fail <<< "hi" 2>&1 >/dev/null | grep -q '/thread-new d-fail' \
  && ok "the exit-4 diagnostic names /thread-new, a command that exists" || bad "exit-4 diagnostic does not name /thread-new"
bash "$DISPATCH" d-absent --require-existing <<< "hi" >/dev/null 2>&1; rc=$?
[[ "$rc" -eq 6 ]] && ok "dispatch.sh forwards --require-existing: a missing thread exits 6" || bad "dispatch --require-existing rc=$rc"
rm -rf "$SD"
FAKE_CODEX_EXIT=1 bash "$DISPATCH" d-fail2 <<< "hi" >/dev/null 2>&1; rc=$?
[[ "$rc" -eq 3 ]] && ok "an exec failure reaches the caller as 3" || bad "exec failure became rc=$rc"

# An oversized wait counter must fall back, not poison every comparison: on
# bash 3.2 a 20-digit value makes `[ -ge ]` error on each poll, so the bounded
# handoff this script promises never happens.
rm -rf "$SD"
OUT="$(cd "$REPO" && CC_DISPATCH_WAIT=99999999999999999999 bash "$DISPATCH" d-bigwait <<< "hi" 2>"$T/derr")"; rc=$?
[[ "$rc" -eq 0 && "$OUT" == "FAKE_REPLY" ]] && ok "an absurd CC_DISPATCH_WAIT falls back to the default" || bad "oversized wait broke the dispatch (rc=$rc out='$OUT')"
grep -q 'integer expression' "$T/derr" && bad "arithmetic error leaked from the oversized wait" || ok "and no arithmetic error is emitted"

# A value-taking flag BEFORE the thread must not be mistaken for the thread:
# the driver parses option/value pairs and accepts the positional anywhere, so a
# value-blind scan here watched a thread that does not exist while the dispatch
# ran fine under its real name.
rm -rf "$SD"
OUT="$(cd "$REPO" && bash "$DISPATCH" --topic "a label" d-flagfirst <<< "hi" 2>"$T/derr")"; rc=$?
[[ "$rc" -eq 0 && "$OUT" == "FAKE_REPLY" ]] && ok "a flag before the thread still returns the reply" || bad "flag-first dispatch rc=$rc out='$OUT'"
[[ -s "$SD/d-flagfirst.id" ]] && ok "and the thread it watched is the one that ran" || bad "watched the wrong thread: $(ls "$SD" 2>/dev/null | tr '\n' ' ')"

rm -rf "$SD"
SLOWISH="$T/slowish"; mkdir -p "$SLOWISH"
printf '#!/usr/bin/env bash\nsleep 4\nexec "%s" "$@"\n' "$(command -v codex)" > "$SLOWISH/codex"; chmod +x "$SLOWISH/codex"
OUT="$(cd "$REPO" && PATH="$SLOWISH:$PATH" CC_DISPATCH_WAIT=1 bash "$DISPATCH" d-bg --background <<< "hi" 2>"$T/derr")"; rc=$?
[[ "$rc" -eq 0 && "$OUT" == "FAKE_REPLY" ]] && ok "--background waits past the foreground window and returns the reply" || bad "background rc=$rc out='$OUT' $(tail -2 "$T/derr")"
echo "== the printed watch command works from another directory =="
rm -rf "$SD"; git init -q "$T/else where"
OUT="$(cd "$REPO" && PATH="$SLOWISH:$PATH" CC_DISPATCH_WAIT=1 bash "$DISPATCH" d-else <<< "hi" 2>"$T/derr")"; rc=$?
WATCH_CMD="$(sed -n 's/^  \(".*--watch .*\)$/\1/p' "$T/derr")"
OUT="$(cd "$T/else where" && bash -c "$WATCH_CMD" 2>"$T/derr2")"; wrc=$?
[[ "$rc" -eq 20 && "$wrc" -eq 0 && "$OUT" == "FAKE_REPLY" ]] && ok "as printed, it finds the dispatch it was printed for" || bad "watch elsewhere rc=$rc/$wrc out='$OUT' cmd=$WATCH_CMD $(tail -3 "$T/derr2")"
echo "== a failure before Codex starts does not print an earlier diagnostic =="
rm -rf "$SD"; mkdir -p "$SD"
echo 'error of an earlier dispatch' > "$SD/d-old.last-error.jsonl"
bash "$DISPATCH" d-old --require-existing <<< "hi" >/dev/null 2>"$T/derr"; rc=$?
[[ "$rc" -eq 6 ]] && grep -q 'No existing thread' "$T/derr" && ! grep -q 'earlier dispatch' "$T/derr" \
  && ok "only this dispatch's own error is shown" || bad "stale diagnostic rc=$rc: $(cat "$T/derr")"
echo "== a slow git status does not cost the detached worker its handshake =="
rm -rf "$SD"
SLOWGIT="$T/slowgit"; mkdir -p "$SLOWGIT"
printf '#!/usr/bin/env bash\ncase "$*" in *"status --porcelain"*) [ -e "%s/once" ] || { : > "%s/once"; sleep 6; } ;; esac\nexec "%s" "$@"\n' \
  "$SLOWGIT" "$SLOWGIT" "$(command -v git)" > "$SLOWGIT/git"; chmod +x "$SLOWGIT/git"
OUT="$(cd "$REPO" && PATH="$SLOWGIT:$PATH" FAKE_CODEX_CALLS="$T/slowgit.calls" bash "$DISPATCH" d-slowgit <<< "hi" 2>"$T/derr")"; rc=$?
[[ "$rc" -eq 0 && "$OUT" == "FAKE_REPLY" && "$(wc -l < "$T/slowgit.calls" | tr -d ' ')" == 1 ]] && ! grep -q 'timed out' "$T/derr" \
  && ok "the worker reports ready before the slow preflight" || bad "slow git rc=$rc out='$OUT' $(cat "$T/derr")"
rm -rf "$SLOWGIT"
echo "== a leftover child that cannot be signalled does not lose the reply =="
python3 - "$(dirname "$DRIVER")/process-group.py" <<'PY' && ok "the reviewer's own exit status survives the cleanup" || bad "process-group lost the exit status to a cleanup error"
import os, runpy, sys
module = runpy.run_path(sys.argv[1])
def zombies_only(pid, signum):
    raise PermissionError(1, 'Operation not permitted')
os.killpg = zombies_only
sys.argv = ['process-group.py', 'sh', '-c', 'exit 3']
sys.exit(0 if module['main']() == 3 else 1)
PY
echo "== diagnostics cut inside a character still print =="
CUT="$(printf 'token=abcdefghijklmnop \342\206\222 end' | tail -c 5 | LC_ALL=en_US.UTF-8 bash "$(dirname "$DRIVER")/redact.sh" 2>&1)"; rc=$?
[[ "$rc" -eq 0 && "$CUT" == *end ]] && ok "redact.sh survives a tail that starts inside a character" || bad "redact rc=$rc out='$CUT'"
CUT="$(printf '\222 token=abcdefghijklmnop sk-abcdefghijkl\342\200\224x' | bash "$(dirname "$DRIVER")/redact.sh")"
[[ "$CUT" == *"token=[redacted]"* && "$CUT" == *"$(printf '[redacted]\342\200\224x')" ]] && ok "it still masks what follows, and leaves the next character whole" || bad "redact after a cut: '$CUT'"
CUT="$(printf 'sk-abcdef…abcdefghijklmnop x\nsk-abcdefghijkl…WXYZ1234 y\n' | bash "$(dirname "$DRIVER")/redact.sh")"
[[ "$CUT" == $'sk-abcdef…[redacted] x\nsk-abcdef…[redacted] y' ]] \
  && ok "a key that already carries an ellipsis is masked to its end" || bad "redact with an ellipsis: '$CUT'"
WORDS='docs/task-management.md:12 risk-assessment disk-utilization'
CUT="$(bash "$(dirname "$DRIVER")/redact.sh" <<< "$WORDS")"
[[ "$CUT" == "$WORDS" ]] && ok "a word that contains sk- is not a key" || bad "words masked: '$CUT'"
CUT="$(printf '%s\n' '{"m":"\nsk-abcdefghijklmnop"} KEYsk-abcdefghijklmnop k=sk-abcdefghijklmnop' | bash "$(dirname "$DRIVER")/redact.sh")"
[[ "$CUT" == '{"m":"\nsk-abcdef…[redacted]"} KEYsk-abcdef…[redacted] k=sk-abcdef…[redacted]' ]] \
  && ok "a key after an escaped newline, a capital or a sign still is" || bad "keys left: '$CUT'"
CUT="$(printf '%s\n' '\u001b[32msk-proj-abcdefghijkl' 'key%3dsk-proj-abcdefghijkl' '\u003csk-proj-abcdefghijkl\u003e' | bash "$(dirname "$DRIVER")/redact.sh")"
[[ "$CUT" == $'\\u001b[32msk-proj…[redacted]\nkey%3dsk-proj…[redacted]\n\\u003csk-proj…[redacted]\\u003e' ]] \
  && ok "a key after a color code or an encoded sign is too" || bad "keys left after an escape: '$CUT'"
rm -rf "$SD"
SLOWBIN2="$T/slowbin2"; mkdir -p "$SLOWBIN2"
printf '#!/usr/bin/env bash\ntrap "kill %%1 2>/dev/null; exit 143" TERM\nsleep 60 &\nwait %%1\n' > "$SLOWBIN2/codex"
chmod +x "$SLOWBIN2/codex"
OUT="$(cd "$REPO" && PATH="$SLOWBIN2:$PATH" CC_DISPATCH_WAIT=3 bash "$DISPATCH" d-long 2>"$T/derr" <<< "hi")"; rc=$?
# 20, not 3: 3 is the driver's "codex exec failed", and overloading it makes a
# LIVE dispatch indistinguishable from a dead one.
[[ "$rc" -eq 20 ]] && ok "outrunning the wait window exits 20 (handoff, not failure)" || bad "handoff rc=$rc"
[[ -z "$OUT" ]] && ok "and the handoff writes nothing to stdout" || bad "handoff polluted stdout: [$OUT]"
grep -q 'dispatch\.sh" --watch' "$T/derr" \
  && ! grep -q 'bash .*detach-watch.sh' "$T/derr" \
  && ok "and hands off through the already-granted dispatch route" \
  || bad "handoff bypassed dispatch.sh permissions: $(cat "$T/derr")"
grep -qF "\"$(dirname "$DISPATCH")/dispatch.sh\" --watch" "$T/derr" \
  && ! grep -q 'CLAUDE_PLUGIN_ROOT' "$T/derr" \
  && ok "and prints a resolved path, not an unexpanded variable" \
  || bad "handoff command is not runnable as printed: $(cat "$T/derr")"
grep -q -- '--background' "$T/derr" && ok "and names the flag that waits as a background task" || bad "handoff does not name --background: $(cat "$T/derr")"
W="$(pgrep -f "$SLOWBIN2/codex" | head -1)"
[[ -n "$W" ]] && kill -0 "$W" 2>/dev/null && ok "the worker is UNAFFECTED by the handoff" || bad "worker died with the wait window"
pkill -f "$SLOWBIN2/codex" 2>/dev/null
i=0; while [ -e "$SD/d-long.active" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
rm -rf "$SLOWBIN2" "$SD"

echo "== a TERM mid-dispatch is actionable: child killed, lease freed, trace left =="
# bash defers a trap until the current FOREGROUND child finishes, so with a plain
# `codex …` call a TERM arriving mid-dispatch did NOTHING: cleanup never ran, the
# lease was left behind, and codex kept running to finish a paid reply that went
# nowhere. The dispatch runs in the background with `wait` for exactly this.
rm -rf "$SD"
SLOWBIN="$T/slowbin"; mkdir -p "$SLOWBIN"
# The fake must forward TERM itself, or the probe measures the fixture rather
# than the driver — a naive `sleep 300` leaves the SLEEP orphaned and looks like
# a driver bug.
printf '#!/usr/bin/env bash\ntrap "kill %%1 2>/dev/null; exit 143" TERM\nsleep 60 &\nwait %%1\n' > "$SLOWBIN/codex"
chmod +x "$SLOWBIN/codex"
( cd "$REPO" && PATH="$SLOWBIN:$PATH" bash "$DRIVER" abrt <<< "hi" >/dev/null 2>&1 ) &
i=0; while [ ! -f "$SD/abrt.active" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done
# The DRIVER's pid, not the subshell's: `( … ) &` makes $! the subshell, and
# signalling that leaves the driver untouched — the probe would then measure
# nothing. The lease names the driver, which is exactly what we need to signal.
DRVPID="$(cat "$SD/abrt.active" 2>/dev/null | tr -cd '0-9')"
# Wait for the CHILD, not just the lease: the lease can appear just before
# Codex starts, so there may not yet be anything to interrupt.
i=0; CODEXPID=""
while [ -z "$CODEXPID" ] && [ $i -lt 100 ]; do
  CODEXPID="$(pgrep -f "$SLOWBIN/codex" | head -1)"
  [ -n "$CODEXPID" ] || { sleep 0.1; i=$((i+1)); }
done
[[ -n "$DRVPID" ]] && ok "the lease names the dispatching driver" || bad "no lease to read the driver pid from"
[[ -n "$CODEXPID" ]] && ok "codex child is running under the driver" || bad "no codex child to interrupt"
kill -TERM "$DRVPID" 2>/dev/null
i=0; while kill -0 "$DRVPID" 2>/dev/null && [ $i -lt 60 ]; do sleep 0.1; i=$((i+1)); done
sleep 0.5
[[ -n "$CODEXPID" ]] && ! kill -0 "$CODEXPID" 2>/dev/null \
  && ok "the codex child was killed, not left finishing a paid run" || bad "codex child survived the driver"
[[ ! -e "$SD/abrt.active" ]] && ok "lease released" || bad "lease left behind: $(cat "$SD/abrt.active" 2>/dev/null)"
grep -q '^signal=TERM' "$SD/abrt.last-abort" 2>/dev/null && ok "the abort left a trace" || bad "no trace of the killed dispatch"
# An abort trace is metadata, not a model reply; it must not enter the log.
[[ ! -e "$SD/abrt.log" ]] && ok "and nothing was appended to the thread log" || bad "abort grew the model-reply log"
pkill -f "$SLOWBIN/codex" 2>/dev/null
rm -rf "$SLOWBIN" "$SD"

echo "== every function a trap calls is defined before the trap is installed =="
# A trap installed above its handler is a live grenade: a signal arriving in
# between runs `abort_dispatch: command not found`, errexit fires on the 127 and
# the rest of the handler — cleanup, the lease release, exit 143 — never runs.
# Structural, because the install window cannot be hit deterministically.
TRAP_LINE="$(grep -n "^trap '" "$DRIVER" | head -1 | cut -d: -f1)"
for fn in abort_dispatch cleanup; do
  DEF_LINE="$(grep -n "^$fn() {" "$DRIVER" | head -1 | cut -d: -f1)"
  if [[ -n "$DEF_LINE" && -n "$TRAP_LINE" && "$DEF_LINE" -lt "$TRAP_LINE" ]]; then
    ok "$fn is defined before the first trap that calls it"
  else
    bad "$fn defined at line ${DEF_LINE:-?}, after the trap at ${TRAP_LINE:-?}"
  fi
done

echo "== a codex that IGNORES TERM is escalated before the lease is released =="
# The handler sent one TERM and let cleanup release the lease immediately. A
# codex that delays or ignores it keeps running — paid, writing into temp files
# about to be deleted — while another dispatch can acquire the same thread. The
# existing fake forwards TERM promptly, so it cannot show this.
rm -rf "$SD"
STUBBORN="$T/stubborn"; mkdir -p "$STUBBORN"
# It announces itself only AFTER `trap "" TERM` is installed. Waiting on pgrep
# instead signalled the driver during the child's startup window, so the child
# died of a plain TERM it had not yet learned to ignore and the escalation was
# never entered — the assertion below passed with the whole KILL block deleted.
rm -f "$STUBBORN/ready"
cat > "$STUBBORN/codex" <<S
#!/usr/bin/env bash
trap "" TERM
printf '%s' "\$\$" > "$STUBBORN/ready"
sleep 60
S
chmod +x "$STUBBORN/codex"
( cd "$REPO" && PATH="$STUBBORN:$PATH" bash "$DRIVER" stub1 <<< "hi" >/dev/null 2>&1 ) &
i=0; while [ ! -f "$SD/stub1.active" ] && [ $i -lt 60 ]; do sleep 0.1; i=$((i+1)); done
# The DRIVER's pid from the lease, not $!: `( … ) &` makes $! the subshell, and
# signalling that leaves the driver untouched.
DRVPID="$(cat "$SD/stub1.active" 2>/dev/null | tr -cd '0-9')"
# The child starts a moment after the lease. Wait for its own announcement,
# not for the process table.
i=0; CPID=""
while [ -z "$CPID" ] && [ $i -lt 100 ]; do
  CPID="$(cat "$STUBBORN/ready" 2>/dev/null | tr -cd '0-9')"
  [ -n "$CPID" ] || { sleep 0.1; i=$((i+1)); }
done
[[ -n "$CPID" ]] && ok "a TERM-ignoring codex is running" || bad "no stubborn child to escalate against"
kill -TERM "$DRVPID" 2>/dev/null
i=0; while kill -0 "$DRVPID" 2>/dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done
[[ -n "$CPID" ]] && ! kill -0 "$CPID" 2>/dev/null \
  && ok "it is KILLed rather than left running against a released lease" || bad "stubborn codex survived the driver"
[[ ! -e "$SD/stub1.active" ]] && ok "and the lease is released only after that" || bad "lease left behind"
pkill -f "$STUBBORN/codex" 2>/dev/null
rm -rf "$STUBBORN" "$SD"

echo "== a killed DETACHED worker publishes the signal status, not 0 =="
# The traps run abort_dispatch before cleanup, and that clobbered $? — cleanup
# published rc=0, so detach-watch.sh matched the pid, took its rc=0 branch and
# reported DONE for a dispatch that was killed mid-flight.
rm -rf "$SD"
SLOWBIN3="$T/slowbin3"; mkdir -p "$SLOWBIN3"
printf '#!/usr/bin/env bash\ntrap "kill %%1 2>/dev/null; exit 143" TERM\nsleep 60 &\nwait %%1\n' > "$SLOWBIN3/codex"
chmod +x "$SLOWBIN3/codex"
OUT="$(cd "$REPO" && PATH="$SLOWBIN3:$PATH" bash "$DRIVER" dkill --detach <<< "hi" 2>&1)"
DKPID="$(sed -n 's/^DETACHED pid=\([0-9]*\).*/\1/p' <<<"$OUT")"
i=0; while [[ ! -s "$SD/dkill.active" && $i -lt 60 ]]; do sleep 0.1; i=$((i+1)); done
kill -TERM "$DKPID" 2>/dev/null
i=0; while kill -0 "$DKPID" 2>/dev/null && [ $i -lt 60 ]; do sleep 0.1; i=$((i+1)); done
sleep 0.3
DKRC="$(sed -n 's/^rc=//p' "$SD/dkill.detach-status" 2>/dev/null)"
[[ "$DKRC" == "143" ]] && ok "detach-status carries the signal status" || bad "killed worker published rc=$DKRC"
WOUT="$(cd "$REPO" && CC_DETACH_WATCH_TIMEOUT=4 bash "$(dirname "$DRIVER")/detach-watch.sh" dkill "$DKPID" 0 2>&1)"; wrc=$?
[[ "$wrc" -ne 0 ]] && ok "and the watcher calls it a failure, not DONE" || bad "watcher reported success for a killed dispatch"
printf '%s' "$WOUT" | grep -q '^DONE' && bad "watcher printed DONE for a killed dispatch" || ok "and says FAILED instead"
pkill -f "$SLOWBIN3/codex" 2>/dev/null
rm -rf "$SLOWBIN3" "$SD"

echo "== --topic labels only a thread it CREATES =="
# Documented as creation-only. Writing it whenever the sidecar was absent also
# labelled a RESUME of an older unlabelled thread with the current subject.
rm -rf "$SD"; run tno                       # creates the thread, no label
[[ ! -e "$SD/tno.topic" ]] && ok "no label when none was asked for" || bad "unexpected topic file"
run tno --topic "subject of a much later question"
[[ ! -e "$SD/tno.topic" ]] && ok "a resume does not label an existing thread" || bad "resume labelled the thread: $(cat "$SD/tno.topic")"
fresh tno --topic "deliberate relabel"
[[ "$(cat "$SD/tno.topic" 2>/dev/null)" == "deliberate relabel" ]] && ok "a reset name is created again, so it is labelled" || bad "no label after a reset"

echo "== a --topic value equal to --detach survives argument forwarding =="
# The forwarding pass filtered every argument equal to "--detach", including a
# VALUE that happened to be that string, leaving the child a dangling flag.
rm -rf "$SD"; run td --topic "--detach"
[[ "$(cat "$SD/td.topic" 2>/dev/null)" == "--detach" ]] && ok "the literal value is preserved" || bad "topic value eaten: '$(cat "$SD/td.topic" 2>/dev/null)'"

echo "== thread-index applies the driver's PID grammar =="
rm -rf "$SD"; run pg --topic "pid grammar"
printf 'garbage123\n' > "$SD/pg.active"
bash "$(dirname "$DRIVER")/thread-index.sh" --tsv | awk -F'\t' '$1=="pg"{print $6}' | grep -q busy \
  && bad "malformed lease repaired into a live PID (driver treats it as stale)" || ok "malformed lease is not a live owner"
printf '0000000001\n' > "$SD/pg.active"
bash "$(dirname "$DRIVER")/thread-index.sh" --tsv | awk -F'\t' '$1=="pg"{print $6}' | grep -q busy \
  && bad "leading-zero PID accepted" || ok "leading-zero PID rejected, as the driver does"
# Whitespace is corruption too, and it was being repaired away: a padded LIVE
# pid was reported busy while the driver's regex rejects the same bytes as
# stale — this listing told an agent to avoid a thread /review would dispatch to.
printf '  %s  \n' "$$" > "$SD/pg.active"
bash "$(dirname "$DRIVER")/thread-index.sh" --tsv | awk -F'\t' '$1=="pg"{print $6}' | grep -q busy \
  && bad "whitespace-padded PID repaired into a live owner" || ok "whitespace-padded PID rejected, as the driver does"
printf '%s\n' "$$" > "$SD/pg.active"
bash "$(dirname "$DRIVER")/thread-index.sh" --tsv | awk -F'\t' '$1=="pg"{print $6}' | grep -q busy \
  && ok "a well-formed live PID still reads busy" || bad "valid lease no longer detected — the check cannot fail"
rm -f "$SD/pg.active"

echo "== last-abort belongs to the thread, not to whatever ran last =="
# The marker records that a dispatch was KILLED before it could reply. A
# throwaway never writes one (abort_dispatch skips oneshot), so it must not
# delete one either; a reset discards the incarnation the marker described,
# so it must.
rm -rf "$SD"; run la >/dev/null 2>&1
printf 'signal=TERM\nthread=la\n' > "$SD/la.last-abort"
run la --oneshot >/dev/null 2>&1
[[ -f "$SD/la.last-abort" ]] && ok "a successful --oneshot leaves the thread's abort marker alone" || bad "oneshot erased the persistent thread's abort marker"
run la --reset-only
[[ ! -f "$SD/la.last-abort" ]] && ok "a reset discards the abort marker" || bad "the reset kept a marker describing a thread it just destroyed"
rm -rf "$SD"

echo "== thread-index: the surface a skill runs unprompted =="
IDXSH="$(dirname "$DRIVER")/thread-index.sh"
rm -rf "$SD"
# No state dir at all, and a state dir with no .id — the glob must not leak a
# literal "*.id" row into a listing an agent parses.
OUT="$(bash "$IDXSH" 2>&1)"
[[ "$OUT" == *"No active threads"* ]] && ok "no state dir -> plain message" || bad "no-state-dir output: $OUT"
mkdir -p "$SD"; : > "$SD/orphan.log"
OUT="$(bash "$IDXSH" 2>&1)"
{ [[ "$OUT" == *"No active threads"* ]] && [[ "$OUT" != *'*.id'* ]]; } \
  && ok "state dir with no threads -> no unmatched-glob row" || bad "glob leaked: $OUT"
[[ -z "$(bash "$IDXSH" --tsv 2>&1)" ]] && ok "--tsv prints nothing when there is nothing" || bad "--tsv emitted a row for no threads"
rm -f "$SD/orphan.log"
# LAST_ACTIVITY must track the LOG, not the .id: the driver writes .id once, on
# the dispatch that creates the thread, so stat'ing it reports creation time
# under a "last activity" heading.
run ix --topic "index probe"
IDX_FROM_OUTSIDE="$(cd "$T" && CLAUDE_PROJECT_DIR="$REPO" bash "$IDXSH" --tsv 2>&1)"
printf '%s\n' "$IDX_FROM_OUTSIDE" | awk -F'\t' '$1=="ix"{found=1} END{exit !found}' \
  && ok "thread-index follows CLAUDE_PROJECT_DIR when the caller cwd drifts" \
  || bad "thread-index ignored the project root outside cwd: $IDX_FROM_OUTSIDE"
[[ "$(bash "$IDXSH" --tsv | awk -F'\t' '$1=="ix"{print $5}')" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2} ]] \
  && ok "LAST_ACTIVITY is a plain date and time" || bad "LAST_ACTIVITY: $(bash "$IDXSH" --tsv)"
touch -t 202001010000 "$SD/ix.id"
printf '%s\t' "$(bash "$IDXSH" --tsv | awk -F'\t' '$1=="ix"{print $5}')" | grep -q '^2020' \
  && bad "LAST_ACTIVITY still reads the .id mtime" || ok "LAST_ACTIVITY tracks the log, not thread creation"
# A live lease is what makes a dispatch refuse with exit 10; a caller choosing a
# thread has to see it. PID 0 must NOT read as live — kill -0 0 hits the group.
echo $$ > "$SD/ix.active"
bash "$IDXSH" --tsv | awk -F'\t' '$1=="ix"{print $6}' | grep -q busy && ok "a live lease shows busy" || bad "live lease not reported"
echo 0 > "$SD/ix.active"
bash "$IDXSH" --tsv | awk -F'\t' '$1=="ix"{print $6}' | grep -q busy && bad "pid 0 reported busy (kill -0 0 signals the group)" || ok "pid 0 is not a live owner"
rm -f "$SD/ix.active"
# The human table must carry the topic, and one record per line either way.
bash "$IDXSH" | grep -q 'index probe' && ok "human table shows the topic" || bad "topic missing from the table"
[[ "$(bash "$IDXSH" --tsv | wc -l | tr -d ' ')" == "1" ]] && ok "one TSV record per thread" || bad "TSV record count wrong"
rm -rf "$SD"

echo "== detach: missing required python3 -> exit 2, ZERO state =="
rm -rf "$SD"
mkdir -p "$T/isolbin" "$T/dtmp3"
# Minimal PATH farm for runtime preflight, without python3 or setsid.
for tool in bash git cat rm ls mkdir sed grep sleep env xcrun dirname; do
  p="$(command -v "$tool" 2>/dev/null || true)"; [[ -n "$p" ]] && ln -sf "$p" "$T/isolbin/$tool"
done
TMPDIR="$T/dtmp3" PATH="$T/bin:$T/isolbin" run d3 --detach
[[ "$RC" -eq 2 ]] && ok "missing Python -> exit 2" || bad "missing-runtime rc=$RC err=$(cat "$T/err")"
grep -q 'Python 3.8+' "$T/err" && ok "message names the required runtime" || bad "runtime message wrong: $(cat "$T/err")"
[[ ! -e "$SD" ]] && ok "zero state: no state dir" || bad "state dir created: $(ls -A "$SD" 2>/dev/null)"
[[ -z "$(ls -A "$T/dtmp3" 2>/dev/null)" ]] && ok "zero state: no lease, no orphan tmpfiles" || bad "tmpfiles left: $(ls -A "$T/dtmp3")"

echo "== detach: setsid hidden, python3 present -> python isolator end-to-end =="
rm -rf "$SD"
mkdir -p "$T/nosetsid"
# Full PATH farm for a complete dispatch, minus setsid (exercises the python
# isolator even on Linux CI where setsid exists).
for tool in bash git cat mktemp sed awk date wc tr mv rm mkdir rmdir stat touch tail grep diff sleep ls env dirname xcrun head ln; do
  p="$(command -v "$tool" 2>/dev/null || true)"; [[ -n "$p" ]] && ln -sf "$p" "$T/nosetsid/$tool"
done
# python3 is linked from its RESOLVED interpreter, not from `command -v`. Under
# pyenv/asdf `command -v python3` is a shim that re-execs through its own
# manager, which is not in this farm — the shim then exits 127 and the test
# fails on the maintainer's own machine while the product path is fine.
PY_REAL="$(python3 -c 'import sys; print(sys.executable)' 2>/dev/null || command -v python3 2>/dev/null || true)"
# Without Python this fixture cannot exercise the fallback; the dependency
# refusal itself is covered above.
if [[ -z "$PY_REAL" ]]; then
  skip "python3 absent — the python-isolator path did NOT run"
  skip "python3 absent — its reply delivery did NOT run"
else
  ln -sf "$PY_REAL" "$T/nosetsid/python3"
  PATH="$T/bin:$T/nosetsid" run d4 --detach
  [[ "$RC" -eq 0 ]] && grep -q '^DETACHED pid=' <<<"$OUT" && ok "python-isolator handshake completed" || bad "python isolator rc=$RC out=$OUT err=$(cat "$T/err")"
  i=0; while ! grep -q FAKE_REPLY "$SD/d4.log" 2>/dev/null && [[ $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
  grep -q FAKE_REPLY "$SD/d4.log" 2>/dev/null && ok "reply landed via the python isolator" || bad "no reply via python isolator ($(cat "$SD/d4.detach-output" 2>/dev/null))"
fi

echo "== detach: instant child -> READY still observed, no false timeout =="
rm -rf "$SD"
run d5 --detach
[[ "$RC" -eq 0 ]] && grep -q '^DETACHED pid=' <<<"$OUT" && ok "fast child: DETACHED printed with exit 0" || bad "fast child rc=$RC out=$OUT err=$(cat "$T/err")"
grep -qi 'timed out' "$T/err" && bad "false timeout reported for a fast child" || ok "no false timeout (child never deletes READY)"
i=0; while ! grep -q FAKE_REPLY "$SD/d5.log" 2>/dev/null && [[ $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
grep -q FAKE_REPLY "$SD/d5.log" 2>/dev/null && ok "fast child: reply landed" || bad "fast child: no reply"

echo "== detach: first-ever detach in a fresh repo (no state dir at all) =="
REPO2="$T/repo2"
mkdir -p "$REPO2" && cd "$REPO2"
git init -q -b main . && git config user.email t@t.t && git config user.name t
echo y > g.txt && git add g.txt && git commit -qm init
run d7 --detach
[[ "$RC" -eq 0 ]] && grep -q '^DETACHED pid=' <<<"$OUT" && ok "first detach succeeds with no pre-existing state dir" || bad "fresh-repo detach rc=$RC out=$OUT err=$(cat "$T/err")"
i=0; while ! grep -q FAKE_REPLY "$SD/d7.log" 2>/dev/null && [[ $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
grep -q FAKE_REPLY "$SD/d7.log" 2>/dev/null && ok "thread log created + reply landed" || bad "no reply in the fresh repo"
[[ -f "$SD/d7.detach-output" ]] && ok "sidecar created" || bad "no sidecar in the fresh repo"
cd "$REPO"

echo "== detach: launcher killed mid-handshake leaves no tmpfiles =="
rm -rf "$SD"
mkdir -p "$T/dtmp8" "$T/slowisol"
# A setsid stub that never execs the child: READY is never written, so the
# launcher sits in its poll loop — exactly the window where a TERM must not
# leak the launcher-owned prompt/READY tmpfiles.
cat > "$T/slowisol/setsid" <<'S'
#!/usr/bin/env bash
sleep 15
S
chmod +x "$T/slowisol/setsid"
TMPDIR="$T/dtmp8" PATH="$T/slowisol:$PATH" bash "$DRIVER" d8 --detach <<< "ping" > "$T/d8.out" 2>&1 &
LPID=$!
i=0; while [[ -z "$(ls -A "$T/dtmp8" 2>/dev/null)" && $i -lt 50 ]]; do sleep 0.1; i=$((i+1)); done
[[ -n "$(ls -A "$T/dtmp8" 2>/dev/null)" ]] && ok "prompt/READY tmpfiles allocated during the handshake" || bad "no tmpfiles ever appeared"
kill -TERM "$LPID" 2>/dev/null
wait "$LPID" 2>/dev/null
i=0; while [[ -n "$(ls -A "$T/dtmp8" 2>/dev/null)" && $i -lt 20 ]]; do sleep 0.1; i=$((i+1)); done
[[ -z "$(ls -A "$T/dtmp8" 2>/dev/null)" ]] && ok "TERM mid-handshake left no tmpfiles" || bad "leftover tmpfiles: $(ls -A "$T/dtmp8")"

echo "== atomic lease: barrier-controlled two-driver race -> exactly one dispatch =="
cd "$REPO"
rm -rf "$SD"
mkdir -p "$T/racebin"
REAL_MKDIR="$(command -v mkdir)"
# A PATH mkdir stub that BARRIERS on the .active.lock claim: both drivers
# block until both have reached the mutex mkdir, then race it — the exact
# check-then-overwrite window the mutex must close.
cat > "$T/racebin/mkdir" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in *.active.lock)
    echo x >> "$T/race.barrier"
    i=0
    while [ "\$(wc -l < "$T/race.barrier" | tr -d ' ')" -lt 2 ] && [ "\$i" -lt 100 ]; do sleep 0.05; i=\$((i+1)); done
  ;; esac
done
exec "$REAL_MKDIR" "\$@"
STUB
chmod +x "$T/racebin/mkdir"
rm -f "$T/race.barrier" "$T/race.calls"
PATH="$T/racebin:$PATH" FAKE_CODEX_SLEEP=2 FAKE_CODEX_CALLS="$T/race.calls" bash "$DRIVER" r1 <<< "ping" > "$T/r1a.out" 2>"$T/r1a.err" &
P1=$!
PATH="$T/racebin:$PATH" FAKE_CODEX_SLEEP=2 FAKE_CODEX_CALLS="$T/race.calls" bash "$DRIVER" r1 <<< "ping" > "$T/r1b.out" 2>"$T/r1b.err" &
P2=$!
wait "$P1"; RC1=$?
wait "$P2"; RC2=$?
CALLS="$(wc -l < "$T/race.calls" 2>/dev/null | tr -d ' ')"
[[ "$CALLS" == "1" ]] && ok "stub codex reached EXACTLY once" || bad "stub invocations: ${CALLS:-0}"
if [[ ( "$RC1" -eq 0 && "$RC2" -eq 10 ) || ( "$RC1" -eq 10 && "$RC2" -eq 0 ) ]]; then
  ok "one dispatch succeeded, the other refused with exit 10 (rc1=$RC1 rc2=$RC2)"
else
  bad "race exit codes: rc1=$RC1 rc2=$RC2 (err1: $(cat "$T/r1a.err"); err2: $(cat "$T/r1b.err"))"
fi
grep -q 'busy' "$T/r1a.err" "$T/r1b.err" && ok "loser explained the refusal" || bad "no busy message: $(cat "$T/r1a.err" "$T/r1b.err")"
[[ ! -e "$SD/r1.active" && ! -e "$SD/r1.active.lock" ]] && ok "lease + mutex both released after the race" || bad "leftover lease/lock: $(ls "$SD" 2>/dev/null)"

echo "== busy reset: refused BEFORE any state reset (sidecars byte-for-byte intact) =="
rm -rf "$SD"; mkdir -p "$SD"
printf '%s' "$UUID" > "$SD/n1.id"
echo "3" > "$SD/n1.rounds"
printf 'candidate\n' > "$SD/n1.candidate"
printf 'state\n' > "$SD/n1.review-state"
printf 'approved-sha\n' > "$SD/n1.approved"
mkdir -p "$T/n1snap"; cp "$SD"/n1.* "$T/n1snap/"
sleep 30 & NL=$!
printf '%s' "$NL" > "$SD/n1.active"
run n1 --reset-only
[[ "$RC" -eq 10 ]] && ok "busy reset-only loses before deleting state" \
  || bad "busy reset-only rc=$RC err=$(cat "$T/err")"
same=true
for f in n1.id n1.rounds n1.candidate n1.review-state n1.approved; do
  cmp -s "$SD/$f" "$T/n1snap/$f" || { same=false; bad "sidecar changed by refused reset-only: $f"; }
done
$same && ok "reset-only race leaves every sidecar byte-for-byte intact"

echo "== busy + invalid saved ID: refused BEFORE the invalid-ID discard =="
printf 'not-a-uuid' > "$SD/n2.id"
printf '%s' "$NL" > "$SD/n2.active"
run n2
[[ "$RC" -eq 10 ]] && ok "busy thread with invalid .id -> exit 10" || bad "busy invalid-id rc=$RC err=$(cat "$T/err")"
[[ "$(cat "$SD/n2.id" 2>/dev/null)" == "not-a-uuid" ]] && ok "invalid .id NOT discarded while busy" || bad ".id touched: '$(cat "$SD/n2.id" 2>/dev/null)'"
run n2 --reset-only
[[ "$RC" -eq 10 && "$(cat "$SD/n2.id" 2>/dev/null)" == "not-a-uuid" ]] && ok "busy reset + invalid .id: refused, .id intact" || bad "busy reset invalid-id rc=$RC id='$(cat "$SD/n2.id" 2>/dev/null)'"
kill "$NL" 2>/dev/null; wait "$NL" 2>/dev/null

echo "== stale acquisition mutex (crashed acquirer) is stolen, dispatch proceeds =="
rm -rf "$SD"; mkdir -p "$SD/s1.active.lock"
touch -t 202001010000 "$SD/s1.active.lock"
run s1
[[ "$RC" -eq 0 && "$OUT" == "FAKE_REPLY" ]] && ok "stale lock stolen, dispatch went through" || bad "stale-lock rc=$RC err=$(cat "$T/err")"
[[ ! -e "$SD/s1.active.lock" ]] && ok "stolen lock released after the dispatch" || bad "lock left behind"

echo "== FRESH foreign acquisition mutex refuses the dispatch (exit 10) =="
mkdir -p "$SD/s2.active.lock"
export FAKE_CODEX_ARGV="$T/s2argv"; rm -f "$T/s2argv"
run s2
[[ "$RC" -eq 10 ]] && ok "fresh foreign lock -> exit 10" || bad "fresh-lock rc=$RC err=$(cat "$T/err")"
grep -q 'concurrent lease acquisition' "$T/err" && ok "refusal names the lock contention" || bad "lock message: $(cat "$T/err")"
[[ ! -e "$T/s2argv" ]] && ok "stub codex never ran under the foreign lock" || bad "dispatch ran despite the lock"
[[ -d "$SD/s2.active.lock" ]] && ok "foreign lock left in place (not ours to release)" || bad "foreign lock removed"
unset FAKE_CODEX_ARGV
rm -rf "$SD/s2.active.lock"

echo "== live-owner acquisition mutex is NEVER stolen, regardless of age =="
rm -rf "$SD"; mkdir -p "$SD/o1.active.lock"
sleep 30 & LOCKOWNER=$!
printf '%s' "$LOCKOWNER" > "$SD/o1.active.lock/owner"
touch -t 202001010000 "$SD/o1.active.lock"   # old mtime must NOT permit the steal
export FAKE_CODEX_ARGV="$T/o1argv"; rm -f "$T/o1argv"
run o1
[[ "$RC" -eq 10 ]] && ok "old lock with LIVE owner -> exit 10" || bad "live-owner lock rc=$RC err=$(cat "$T/err")"
grep -q "pid=$LOCKOWNER" "$T/err" && ok "refusal names the live lock holder" || bad "holder not named: $(cat "$T/err")"
[[ -d "$SD/o1.active.lock" ]] && ok "live-owner lock left in place" || bad "live-owner lock stolen"
[[ "$(cat "$SD/o1.active.lock/owner" 2>/dev/null)" == "$LOCKOWNER" ]] && ok "owner token untouched" || bad "owner token altered: '$(cat "$SD/o1.active.lock/owner" 2>/dev/null)'"
[[ ! -e "$T/o1argv" ]] && ok "stub codex never ran under the live-owner lock" || bad "dispatch ran despite the live-owner lock"
kill "$LOCKOWNER" 2>/dev/null; wait "$LOCKOWNER" 2>/dev/null
unset FAKE_CODEX_ARGV
rm -rf "$SD/o1.active.lock"

echo "== dead-owner acquisition mutex is stolen even when FRESH -> one dispatch =="
sleep 0 & DOP=$!; wait "$DOP" 2>/dev/null
mkdir -p "$SD/o2.active.lock"
printf '%s' "$DOP" > "$SD/o2.active.lock/owner"   # fresh mtime: age must not matter
rm -f "$T/o2.calls"
FAKE_CODEX_CALLS="$T/o2.calls" run o2
[[ "$RC" -eq 0 && "$OUT" == "FAKE_REPLY" ]] && ok "dead-owner lock stolen, dispatch went through" || bad "dead-owner steal rc=$RC err=$(cat "$T/err")"
[[ "$(wc -l < "$T/o2.calls" 2>/dev/null | tr -d ' ')" == "1" ]] && ok "exactly one dispatch over the dead-owner lock" || bad "dispatch count: $(wc -l < "$T/o2.calls" 2>/dev/null | tr -d ' ')"
[[ ! -e "$SD/o2.active.lock" ]] && ok "reclaimed lock released after the dispatch" || bad "lock left behind"

echo "== crashed active-lock reclaimer is recovered too =="
rm -rf "$SD"; mkdir -p "$SD/o2r.active.lock" "$SD/o2r.active.lock-reclaim"
printf '%s' "$DOP" > "$SD/o2r.active.lock/owner"
printf '%s' "$DOP" > "$SD/o2r.active.lock-reclaim/owner"
run o2r
[[ "$RC" -eq 0 && "$OUT" == "FAKE_REPLY" ]] \
  && ok "dead active-lock reclaimer recovered without manual cleanup" \
  || bad "dead active-lock reclaimer blocked dispatch (rc=$RC err=$(cat "$T/err"))"
[[ ! -e "$SD/o2r.active.lock" && ! -e "$SD/o2r.active.lock-reclaim" ]] \
  && ok "both active acquisition locks released" || bad "active lock state leaked"

echo "== stale active-lock contention still permits exactly one dispatch =="
rm -rf "$SD"; mkdir -p "$SD/o2c.active.lock"
printf '%s' "$DOP" > "$SD/o2c.active.lock/owner"
rm -f "$T/o2c.calls"
declare -a O2C_PIDS=()
for i in {1..8}; do
  FAKE_CODEX_SLEEP=2 FAKE_CODEX_CALLS="$T/o2c.calls" \
    bash "$DRIVER" o2c <<< "ping" > "$T/o2c.$i.out" 2> "$T/o2c.$i.err" &
  O2C_PIDS+=("$!")
done
successes=0; refusals=0
for i in {1..8}; do
  wait "${O2C_PIDS[$((i-1))]}"; o2c_rc=$?
  [ "$o2c_rc" -eq 0 ] && successes=$((successes+1))
  [ "$o2c_rc" -eq 10 ] && refusals=$((refusals+1))
done
calls="$(wc -l < "$T/o2c.calls" 2>/dev/null | tr -d ' ')"
[[ "$successes" -eq 1 && "$refusals" -eq 7 && "$calls" == 1 ]] \
  && ok "eight stale-lock contenders serialize to one paid dispatch" \
  || bad "stale contention bypassed serialization (success=$successes refusal=$refusals calls=${calls:-0})"
[[ ! -e "$SD/o2c.active.lock" && ! -e "$SD/o2c.active.lock-reclaim" ]] \
  && ok "stale-contention locks released" || bad "stale-contention lock leaked"

echo "== robbed acquirer aborts before the lease write (no .active, robber's lock intact) =="
rm -rf "$SD"
mkdir -p "$T/robbin"
REAL_CAT="$(command -v cat)"
# A PATH cat stub that swaps the owner token to a foreign PID the first time
# the driver reads it back — simulating a stale-takeover robbing this acquirer
# between its mkdir + token write and its lease write.
cat > "$T/robbin/cat" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in *.active.lock/owner)
    if [ -f "\$a" ] && [ ! -e "$T/robbed" ]; then
      printf '%s' 424242 > "\$a"
      : > "$T/robbed"
    fi
  ;; esac
done
exec "$REAL_CAT" "\$@"
STUB
chmod +x "$T/robbin/cat"
rm -f "$T/robbed"
export FAKE_CODEX_ARGV="$T/o3argv"; rm -f "$T/o3argv"
OUT="$(PATH="$T/robbin:$PATH" bash "$DRIVER" o3 2>"$T/err" <<< "ping")"; RC=$?
[[ "$RC" -eq 10 ]] && ok "robbed acquirer -> exit 10" || bad "robbed rc=$RC err=$(cat "$T/err")"
[[ ! -e "$SD/o3.active" ]] && ok "no lease written by the robbed acquirer" || bad ".active written despite the robbery"
[[ -d "$SD/o3.active.lock" && "$(cat "$SD/o3.active.lock/owner" 2>/dev/null)" == "424242" ]] && ok "robber's lock + owner token left intact" || bad "robber's lock touched: owner='$(cat "$SD/o3.active.lock/owner" 2>/dev/null)'"
[[ ! -e "$T/o3argv" ]] && ok "stub codex never ran for the robbed acquirer" || bad "dispatch ran despite losing the lock"
unset FAKE_CODEX_ARGV
rm -rf "$SD/o3.active.lock"

echo "== live acquirer paused BEFORE the token write cannot clobber a reclaimer's token =="
# The mkdir→owner-token window: A wins the mkdir but stalls before publishing
# its token; after 60s B legitimately reclaims the ownerless dir and writes
# ITS token. A's resumed token write must FAIL (noclobber) — an unguarded
# overwrite would hand both processes a verified claim (double dispatch).
rm -rf "$SD"
mkdir -p "$T/pausebin"
REAL_MKDIR2="$(command -v mkdir)"
# PATH mkdir stub for driver A: after WINNING the .active.lock mkdir it pauses
# (marker + flag-file wait) — exactly the pre-token stall under test.
cat > "$T/pausebin/mkdir" <<STUB
#!/usr/bin/env bash
"$REAL_MKDIR2" "\$@"; rc=\$?
for a in "\$@"; do
  case "\$a" in *.active.lock)
    if [ "\$rc" -eq 0 ]; then
      : > "$T/p1.a-won"
      i=0
      while [ ! -e "$T/p1.resume-a" ] && [ "\$i" -lt 300 ]; do sleep 0.05; i=\$((i+1)); done
    fi
  ;; esac
done
exit "\$rc"
STUB
chmod +x "$T/pausebin/mkdir"
mkdir -p "$T/verifybin"
REAL_CAT2="$(command -v cat)"
# PATH cat stub for driver B: the FIRST time it reads an EXISTING owner token
# (B's own re-verify, after B reclaimed the lock and wrote its token) it
# pauses — holding B inside its critical section while A resumes.
cat > "$T/verifybin/cat" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in *.active.lock/owner)
    if [ -e "\$a" ] && [ ! -e "$T/p1.b-at-verify" ]; then
      : > "$T/p1.b-at-verify"
      i=0
      while [ ! -e "$T/p1.resume-b" ] && [ "\$i" -lt 300 ]; do sleep 0.05; i=\$((i+1)); done
    fi
  ;; esac
done
exec "$REAL_CAT2" "\$@"
STUB
chmod +x "$T/verifybin/cat"
rm -f "$T/p1.a-won" "$T/p1.resume-a" "$T/p1.b-at-verify" "$T/p1.resume-b" "$T/p1.calls"
PATH="$T/pausebin:$PATH" FAKE_CODEX_CALLS="$T/p1.calls" bash "$DRIVER" p1 <<< "ping" > "$T/p1a.out" 2>"$T/p1a.err" &
PA=$!
i=0; while [[ ! -e "$T/p1.a-won" && $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
[[ -e "$T/p1.a-won" ]] && ok "A won the mkdir and paused before the token write" || bad "A never reached the pause"
touch -t 202001010000 "$SD/p1.active.lock"   # age the ownerless lock past the 60s reclaim threshold
PATH="$T/verifybin:$PATH" FAKE_CODEX_CALLS="$T/p1.calls" bash "$DRIVER" p1 <<< "ping" > "$T/p1b.out" 2>"$T/p1b.err" &
PB=$!
i=0; while [[ ! -e "$T/p1.b-at-verify" && $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
[[ -e "$T/p1.b-at-verify" ]] && ok "B reclaimed the ownerless lock and holds its token" || bad "B never reached its re-verify"
[[ "$(cat "$SD/p1.active.lock/owner" 2>/dev/null)" == "$PB" ]] && ok "owner token names B" || bad "owner token: '$(cat "$SD/p1.active.lock/owner" 2>/dev/null)' expected $PB"
: > "$T/p1.resume-a"          # A resumes exactly at its owner-token write
wait "$PA"; RCA=$?
[[ "$RCA" -eq 10 ]] && ok "resumed pre-token loser A refused with exit 10" || bad "A rc=$RCA err=$(cat "$T/p1a.err")"
[[ "$(cat "$SD/p1.active.lock/owner" 2>/dev/null)" == "$PB" ]] && ok "B's token intact after A's refused write" || bad "B's token clobbered: '$(cat "$SD/p1.active.lock/owner" 2>/dev/null)'"
: > "$T/p1.resume-b"          # release B — it must dispatch normally
wait "$PB"; RCB=$?
[[ "$RCB" -eq 0 ]] && ok "reclaimer B dispatched successfully" || bad "B rc=$RCB err=$(cat "$T/p1b.err")"
P1CALLS="$(wc -l < "$T/p1.calls" 2>/dev/null | tr -d ' ')"
[[ "$P1CALLS" == "1" ]] && ok "exactly one dispatch total" || bad "dispatch count: ${P1CALLS:-0}"
[[ ! -e "$SD/p1.active" && ! -e "$SD/p1.active.lock" ]] && ok "lease + lock released after the pair" || bad "leftovers: $(ls "$SD" 2>/dev/null)"

echo "== detach: aborted handshake reaps a delayed READY-writing child =="
rm -rf "$SD"
mkdir -p "$T/dtmp9" "$T/delayisol"
# A fake isolator that IGNORES the real child and becomes a delayed sleeper:
# it records its PID, waits, then would recreate READY and keep living —
# unless the launcher's abort path actually terminates it.
# It must read the READY path out of ARGV, as the real child now does: the
# driver stopped exporting CC_CODEX_READY_FILE (the role travels in
# `--detach-child <ready> <prompt>`), so a fixture still reading the env var
# could never recreate the file and the assertion below could not fail.
cat > "$T/delayisol/setsid" <<S
#!/usr/bin/env bash
ready=""; prev=""
for a in "\$@"; do
  [[ "\$prev" == "--detach-child" ]] && { ready="\$a"; break; }
  prev="\$a"
done
# The test polls for the PID and then reads the ready path, so the path is written first.
printf '%s' "\$ready" > "$T/d9.readypath"
echo \$\$ > "$T/sleeper.pid"
sleep 2
printf '%s' "\$\$" > "\$ready"
sleep 30
S
chmod +x "$T/delayisol/setsid"
rm -f "$T/sleeper.pid"
TMPDIR="$T/dtmp9" PATH="$T/delayisol:$PATH" bash "$DRIVER" d9 --detach <<< "ping" > "$T/d9.out" 2>&1 &
LPID9=$!
i=0; while [[ ! -s "$T/sleeper.pid" && $i -lt 50 ]]; do sleep 0.1; i=$((i+1)); done
[[ -s "$T/sleeper.pid" ]] && ok "delayed child spawned and reported its PID" || bad "child never spawned"
# Without this the resurrection below is impossible for the wrong reason, and
# the "no READY resurrection" check passes with the launcher's guard deleted.
[[ -s "$T/d9.readypath" ]] && ok "and it can name the READY file it would resurrect" \
  || bad "fixture found no --detach-child ready path in argv"
kill -TERM "$LPID9" 2>/dev/null
wait "$LPID9" 2>/dev/null
SLEEPER="$(cat "$T/sleeper.pid" 2>/dev/null)"
i=0; while kill -0 "$SLEEPER" 2>/dev/null && [[ $i -lt 30 ]]; do sleep 0.1; i=$((i+1)); done
kill -0 "$SLEEPER" 2>/dev/null && bad "delayed child still alive after the launcher TERM" || ok "delayed child terminated by the abort path"
sleep 2.5   # ride past the child's READY-write moment — nothing may recreate it
[[ -z "$(ls -A "$T/dtmp9" 2>/dev/null)" ]] && ok "no READY resurrection, no leftover tmpfiles" || bad "leftovers: $(ls -A "$T/dtmp9")"

echo "== detach: handshake-timeout path also reaps a never-ready child =="
rm -rf "$SD"
mkdir -p "$T/dtmp10" "$T/noreadyisol"
# Never writes READY at all: the launcher must hit the 5s timeout, TERM the
# spawn, and CONFIRM it is gone before removing its tmpfiles.
cat > "$T/noreadyisol/setsid" <<S
#!/usr/bin/env bash
echo \$\$ > "$T/noready.pid"
sleep 60
S
chmod +x "$T/noreadyisol/setsid"
rm -f "$T/noready.pid"
TMPDIR="$T/dtmp10" PATH="$T/noreadyisol:$PATH" run d10 --detach
[[ "$RC" -eq 9 ]] && ok "never-ready child -> exit 9" || bad "timeout rc=$RC err=$(cat "$T/err")"
NRPID="$(cat "$T/noready.pid" 2>/dev/null)"
i=0; while kill -0 "$NRPID" 2>/dev/null && [[ $i -lt 30 ]]; do sleep 0.1; i=$((i+1)); done
kill -0 "$NRPID" 2>/dev/null && bad "never-ready child survived the timeout reap" || ok "never-ready child confirmed terminated"
[[ -z "$(ls -A "$T/dtmp10" 2>/dev/null)" ]] && ok "timeout path left no tmpfiles" || bad "leftovers: $(ls -A "$T/dtmp10")"

echo "== detach: child refusal (live foreign mutex) propagates exit 10, well under the 5s timeout =="
# The launcher's fast-fail pre-check covers only <thread>.active; a held
# ACQUISITION MUTEX is detected by the child AFTER the spawn — it exits 10
# without READY, and the parent must report THAT, not a 9-timeout.
rm -rf "$SD"; mkdir -p "$SD/e1.active.lock" "$T/dtmp11"
sleep 30 & E1OWNER=$!
printf '%s' "$E1OWNER" > "$SD/e1.active.lock/owner"
T0=$(date +%s)
TMPDIR="$T/dtmp11" run e1 --detach
T1=$(date +%s)
[[ "$RC" -eq 10 ]] && ok "detached dispatch against a live mutex -> exit 10" || bad "detach mutex rc=$RC err=$(cat "$T/err")"
[[ $((T1 - T0)) -lt 5 ]] && ok "refusal propagated early ($((T1 - T0))s < 5s timeout)" || bad "took $((T1 - T0))s — waited out the timeout"
grep -qi 'timed out' "$T/err" && bad "refusal misreported as a handshake timeout" || ok "no timeout misreport"
i=0; while [[ -n "$(ls -A "$T/dtmp11" 2>/dev/null)" && $i -lt 30 ]]; do sleep 0.1; i=$((i+1)); done
[[ -z "$(ls -A "$T/dtmp11" 2>/dev/null)" ]] && ok "early-exit path left no tmpfiles" || bad "leftovers: $(ls -A "$T/dtmp11")"
kill "$E1OWNER" 2>/dev/null; wait "$E1OWNER" 2>/dev/null
rm -rf "$SD/e1.active.lock"

echo "== detach: child refusal (non-regular .active) propagates exit 10 too =="
mkdir -p "$SD/e2.active"
T0=$(date +%s)
run e2 --detach
T1=$(date +%s)
[[ "$RC" -eq 10 ]] && ok "detached dispatch against a directory lease -> exit 10" || bad "detach dir-lease rc=$RC err=$(cat "$T/err")"
[[ $((T1 - T0)) -lt 5 ]] && ok "refusal propagated early ($((T1 - T0))s < 5s)" || bad "took $((T1 - T0))s"
rm -rf "$SD/e2.active"

echo "== detach: restricted ps (fails for EVERY pid) -> kill -0 trusted, no false 9/failure =="
# Regression: a ps that errors was read as "child dead" — in a
# process-restricted sandbox the launcher misreported healthy children.
# The broken-ps shim fails even for $$, so proc_state's self-probe must
# yield UNKNOWN and the launcher must trust kill -0 alone.
rm -rf "$SD"; mkdir -p "$SD" "$T/nops" "$T/dtmp12"
cat > "$T/nops/ps" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
chmod +x "$T/nops/ps"
TMPDIR="$T/dtmp12" FAKE_CODEX_SLEEP=2 PATH="$T/nops:$PATH" run p1 --detach
[[ "$RC" -eq 0 ]] && grep -q '^DETACHED pid=' <<<"$OUT" && ok "broken ps: handshake still completes (kill -0 trusted)" || bad "broken-ps detach rc=$RC out=$OUT err=$(cat "$T/err")"
DP1="$(sed -n 's/^DETACHED pid=\([0-9]*\).*/\1/p' <<<"$OUT")"
i=0; while kill -0 "$DP1" 2>/dev/null && [[ $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
grep -q FAKE_REPLY "$SD/p1.log" 2>/dev/null && ok "reply landed despite broken ps" || bad "no reply with broken ps ($(cat "$SD/p1.detach-output" 2>/dev/null))"

echo "== detach sidecar: truncated per launch (no cross-run interleave) =="
run p2 --detach
DP2="$(sed -n 's/^DETACHED pid=\([0-9]*\).*/\1/p' <<<"$OUT")"
i=0; while kill -0 "$DP2" 2>/dev/null && [[ $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
printf 'STALE_MARKER\n' >> "$SD/p2.detach-output"
run p2 --detach
DP2B="$(sed -n 's/^DETACHED pid=\([0-9]*\).*/\1/p' <<<"$OUT")"
i=0; while kill -0 "$DP2B" 2>/dev/null && [[ $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
grep -q 'STALE_MARKER' "$SD/p2.detach-output" 2>/dev/null && bad "sidecar kept the previous run's output" || ok "sidecar holds the latest run only"

echo "== DETACHED line carries log-offset= for the watcher baseline =="
grep -q 'log-offset=[0-9]' <<<"$OUT" && ok "log-offset printed" || bad "no log-offset in: $OUT"

echo "== detach-watch: reply landed -> exit 0 and prints the detached worker output =="
WATCH="${DRIVER%codex-thread.sh}detach-watch.sh"   # suite cwd is inside the fixture repo — derive from DRIVER, not $0
OFF="$(sed -n 's/.*log-offset=\([0-9]*\).*/\1/p' <<<"$OUT")"
WOUT="$(bash "$DISPATCH" --watch p2 "$DP2B" "$OFF" 2>&1)"; WRC=$?
[[ "$WRC" -eq 0 ]] && grep -q 'DONE' <<<"$WOUT" && grep -q 'FAKE_REPLY' <<<"$WOUT" && ok "the granted dispatch --watch route delivers the landed reply" || bad "dispatch --watch success path rc=$WRC out=$WOUT"

echo "== detach-watch: later foreground round is not attributed to the detached worker =="
rm -rf "$SD"; mkdir -p "$SD"
FAKE_CODEX_REPLY=FIRST_DETACHED run p2a --detach
DP2A="$(sed -n 's/^DETACHED pid=\([0-9]*\).*/\1/p' <<<"$OUT")"
OFF2A="$(sed -n 's/.*log-offset=\([0-9]*\).*/\1/p' <<<"$OUT")"
i=0; while kill -0 "$DP2A" 2>/dev/null && [[ $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
FAKE_CODEX_REPLY=SECOND_FOREGROUND run p2a
WOUT="$(bash "$WATCH" p2a "$DP2A" "$OFF2A" 2>&1)"; WRC=$?
{ [[ "$WRC" -eq 0 ]] && grep -q 'FIRST_DETACHED' <<<"$WOUT" && ! grep -q 'SECOND_FOREGROUND' <<<"$WOUT"; } \
  && ok "watcher reports only its detached worker's reply" || bad "watcher mixed a later round rc=$WRC out=$WOUT"

echo "== detach-watch: worker died, NO status record -> UNKNOWN exit 4 with diagnostics =="
rm -rf "$SD"; mkdir -p "$SD"
printf 'old\n' > "$SD/p3.log"
printf '{"err":"boom"}\n' > "$SD/p3.last-error.jsonl"
printf 'raw child noise\n' > "$SD/p3.detach-output"
BASE="$(wc -c < "$SD/p3.log" | tr -d ' ')"
sleep 0.2 & DEADW=$!; wait "$DEADW" 2>/dev/null
WOUT="$(bash "$WATCH" p3 "$DEADW" "$BASE" 2>&1)"; WRC=$?
[[ "$WRC" -eq 4 ]] && grep -q 'UNKNOWN' <<<"$WOUT" && grep -q 'boom' <<<"$WOUT" && grep -q 'raw child noise' <<<"$WOUT" \
  && ok "no status record -> UNKNOWN (4) with diagnostics" || bad "watcher unknown path rc=$WRC out=$WOUT"

echo "== detach-watch: log GREW but no status record -> still UNKNOWN, never DONE =="
# The SIGKILL-after-strict-append shape: growth alone must not read as success.
printf 'grown beyond baseline\n' >> "$SD/p3.log"
WOUT="$(bash "$WATCH" p3 "$DEADW" "$BASE" 2>&1)"; WRC=$?
[[ "$WRC" -eq 4 ]] && grep -q 'UNKNOWN' <<<"$WOUT" && grep -q 'grown beyond baseline' <<<"$WOUT" \
  && ok "growth without status -> UNKNOWN with the delta shown" || bad "growth-no-status rc=$WRC out=$WOUT"

echo "== detach-watch: status record from a NEWER launch (pid mismatch) -> UNKNOWN =="
printf 'pid=999999\nrc=0\n' > "$SD/p3.detach-status"
WOUT="$(bash "$WATCH" p3 "$DEADW" "$BASE" 2>&1)"; WRC=$?
[[ "$WRC" -eq 4 ]] && grep -q 'UNKNOWN' <<<"$WOUT" \
  && ok "pid-mismatched status -> UNKNOWN, not the other launch's verdict" || bad "pid-mismatch rc=$WRC out=$WOUT"

echo "== detach-watch: standalone directory with no matching dispatch =="
WNG="$T/watchnongit"; mkdir -p "$WNG"
( cd "$WNG" && CLAUDE_PROJECT_DIR="$WNG" bash "$WATCH" x 99999999 ) >/dev/null 2>&1; WRC=$?
[[ "$WRC" -eq 4 ]] && ok "standalone watcher reports unknown dispatch" || bad "watcher non-git rc=$WRC"

echo "== detach-watch: INSTANT child (reply lands before the watcher starts) -> still DONE =="
# B1 regression: log-offset is measured pre-spawn, so a reply appended before
# the watcher's own start is still counted as growth.
rm -rf "$SD"; mkdir -p "$SD"
run p4 --detach
DP4="$(sed -n 's/^DETACHED pid=\([0-9]*\).*/\1/p' <<<"$OUT")"
OFF4="$(sed -n 's/.*log-offset=\([0-9]*\).*/\1/p' <<<"$OUT")"
i=0; while kill -0 "$DP4" 2>/dev/null && [[ $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
sleep 0.3   # ensure the reply/status landed well before the watcher starts
WOUT="$(bash "$WATCH" p4 "$DP4" "$OFF4" 2>&1)"; WRC=$?
[[ "$WRC" -eq 0 ]] && grep -q 'FAKE_REPLY' <<<"$WOUT" && ok "instant child: watcher still reports DONE with the reply" || bad "instant-child watcher rc=$WRC out=$WOUT"

echo "== the watcher trusts the status record over pid liveness =="
# A zombie, or a PID the OS recycled, keeps `kill -0` succeeding for a dispatch
# that already finished — the watcher would then wait out its whole window and
# hand off something with nothing left to hand off. A live surrogate PID with a
# matching status record must be reported DONE immediately.
WSH="$(dirname "$DRIVER")/detach-watch.sh"
sleep 60 & SURROGATE=$!
printf 'pid=%s\nrc=0\n' "$SURROGATE" > "$SD/wsur.detach-status"
printf 'SURROGATE_REPLY\n' > "$SD/wsur.detach-output"
WOUT="$(cd "$REPO" && CC_DETACH_WATCH_TIMEOUT=6 bash "$WSH" wsur "$SURROGATE" 0 2>/dev/null)"; wrc=$?
kill "$SURROGATE" 2>/dev/null
[[ "$wrc" -eq 0 ]] && ok "a published status ends the wait even with the pid alive" || bad "watcher waited out a finished dispatch (rc=$wrc)"
printf '%s' "$WOUT" | grep -q SURROGATE_REPLY && ok "and delivers the reply" || bad "no reply delivered"
rm -f "$SD/wsur.detach-status" "$SD/wsur.detach-output"

echo "== detach-status: published by the worker, pid + rc=0 =="
{ [[ "$(sed -n 's/^pid=//p' "$SD/p4.detach-status" 2>/dev/null)" == "$DP4" ]] \
  && [[ "$(sed -n 's/^rc=//p' "$SD/p4.detach-status" 2>/dev/null)" == "0" ]]; } \
  && ok "detach-status names the worker pid with rc=0" || bad "detach-status wrong: $(cat "$SD/p4.detach-status" 2>/dev/null)"

echo "== the detached role travels in argv, never in the environment =="
# The role markers used to be EXPORTED, so everything the worker started
# inherited them — including the bash Codex runs. A driver invoked from inside
# Codex (the model-invocable second-opinion skill does exactly this) then
# believed IT was the detached child: empty stdout, reply diverted into the
# sidecars, a stale READY file recreated, and the OUTER launcher's prompt
# tmpfile deleted. argv is not inherited; the environment is.
ENVOUT="$T/childenv"; rm -f "$ENVOUT"
FAKE_CODEX_ENVDUMP="$ENVOUT" run pe --detach
DPE="$(sed -n 's/^DETACHED pid=\([0-9]*\).*/\1/p' <<<"$OUT")"
i=0; while kill -0 "$DPE" 2>/dev/null && [[ $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
[[ -s "$ENVOUT" ]] && ok "the detached worker really reached codex" || bad "env dump missing — the probe measured nothing"
grep -q '^CC_CODEX_READY_FILE=\|^CC_CODEX_PROMPT_TMPFILE=' "$ENVOUT" 2>/dev/null \
  && bad "codex inherited the detach control markers" || ok "codex sees no detach control markers"

# And the other direction: markers arriving through the environment must not
# capture a direct invocation.
rm -rf "$SD"
FAKEREADY="$T/fake.ready"; FAKEPROMPT="$T/fake.prompt"; : > "$FAKEPROMPT"; rm -f "$FAKEREADY"
OUT="$(CC_CODEX_READY_FILE="$FAKEREADY" CC_CODEX_PROMPT_TMPFILE="$FAKEPROMPT" bash "$DRIVER" pe2 <<< "ping" 2>/dev/null)"
[[ "$OUT" == "FAKE_REPLY" ]] && ok "an inherited marker does not divert the reply" || bad "inherited markers hijacked the dispatch (out='$OUT')"
[[ ! -f "$FAKEREADY" ]] && ok "and no READY file is forged" || bad "forged a READY file for an ancestor"
[[ -f "$FAKEPROMPT" ]] && ok "and the ancestor's prompt file survives" || bad "deleted an ancestor's prompt tmpfile"
[[ ! -f "$SD/pe2.detach-output" ]] && ok "and nothing is written to the detach sidecars" || bad "reply diverted into detach sidecars"
rm -rf "$SD"

echo "== detach + strict mutation: worker exits 5 with a log append — watcher must FAIL, not DONE =="
# B2 regression: log growth alone is not success. The stub mutates a tracked
# file mid-dispatch; under --strict the worker appends the
# exchange and exits 5 — the watcher must surface that, not report DONE.
echo tracked > mutate-me.txt && git add mutate-me.txt && git commit -qm strict-fixture
run p5 --detach   # non-strict warmup so the thread exists
DP5="$(sed -n 's/^DETACHED pid=\([0-9]*\).*/\1/p' <<<"$OUT")"
i=0; while kill -0 "$DP5" 2>/dev/null && [[ $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
FAKE_CODEX_MUTATE="$PWD/mutate-me.txt" run p5 --detach --strict
DP5B="$(sed -n 's/^DETACHED pid=\([0-9]*\).*/\1/p' <<<"$OUT")"
OFF5="$(sed -n 's/.*log-offset=\([0-9]*\).*/\1/p' <<<"$OUT")"
i=0; while kill -0 "$DP5B" 2>/dev/null && [[ $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
[[ "$(sed -n 's/^rc=//p' "$SD/p5.detach-status" 2>/dev/null)" == "5" ]] \
  && ok "strict worker published rc=5" || bad "strict status: $(cat "$SD/p5.detach-status" 2>/dev/null)"
WOUT="$(bash "$WATCH" p5 "$DP5B" "$OFF5" 2>&1)"; WRC=$?
{ [[ "$WRC" -eq 1 ]] && grep -q 'rc=5' <<<"$WOUT"; } \
  && ok "watcher reports FAILED rc=5 despite the log append" || bad "strict watcher rc=$WRC out=$WOUT"
git checkout -q mutate-me.txt

echo "== concurrent --detach launchers: one DETACHED, one exit 10, winner's sidecar unmixed =="
# B3 regression: the canonical sidecar job boundary is established by the
# lease-owning child — the exit-10 loser must not truncate or write into it.
rm -rf "$SD"; mkdir -p "$SD"
FAKE_CODEX_SLEEP=2 bash "$DRIVER" p6 --detach <<< "ping" > "$T/p6a.out" 2>"$T/p6a.err" &
L1=$!
FAKE_CODEX_SLEEP=2 bash "$DRIVER" p6 --detach <<< "ping" > "$T/p6b.out" 2>"$T/p6b.err" &
L2=$!
wait "$L1"; RC1=$?
wait "$L2"; RC2=$?
if [[ "$RC1" -eq 0 && "$RC2" -eq 10 ]] || [[ "$RC1" -eq 10 && "$RC2" -eq 0 ]]; then
  ok "exactly one launcher won (rcs: $RC1/$RC2)"
else
  bad "concurrent launchers rcs: $RC1/$RC2 ($(cat "$T/p6a.err" "$T/p6b.err" 2>/dev/null | head -3))"
fi
WINOUT="$T/p6a.out"; [[ "$RC2" -eq 0 ]] && WINOUT="$T/p6b.out"
DP6="$(sed -n 's/^DETACHED pid=\([0-9]*\).*/\1/p' "$WINOUT")"
i=0; while [[ -n "$DP6" ]] && kill -0 "$DP6" 2>/dev/null && [[ $i -lt 150 ]]; do sleep 0.1; i=$((i+1)); done
{ grep -q 'FAKE_REPLY' "$SD/p6.detach-output" 2>/dev/null && ! grep -qi 'busy' "$SD/p6.detach-output" 2>/dev/null; } \
  && ok "canonical sidecar holds only the winner's output" || bad "sidecar mixed/missing: $(cat "$SD/p6.detach-output" 2>/dev/null | head -3)"

echo "== detach: successful run's warnings land in detach-stderr and the watcher delivers them =="
# Invalid saved .id: the child discards it with a warning BEFORE dispatching —
# previously that warning died with the launcher's pre-lease tmpfile.
rm -rf "$SD"; mkdir -p "$SD"
printf 'not-a-uuid' > "$SD/p7.id"
run p7 --detach
DP7="$(sed -n 's/^DETACHED pid=\([0-9]*\).*/\1/p' <<<"$OUT")"
OFF7="$(sed -n 's/.*log-offset=\([0-9]*\).*/\1/p' <<<"$OUT")"
i=0; while kill -0 "$DP7" 2>/dev/null && [[ $i -lt 100 ]]; do sleep 0.1; i=$((i+1)); done
grep -qi 'ignor\|invalid\|discard' "$SD/p7.detach-stderr" 2>/dev/null \
  && ok "invalid-ID warning captured in detach-stderr" || bad "no warning in detach-stderr: $(cat "$SD/p7.detach-stderr" 2>/dev/null)"
WOUT="$(bash "$WATCH" p7 "$DP7" "$OFF7" 2>&1)"; WRC=$?
{ [[ "$WRC" -eq 0 ]] && grep -q 'worker warnings' <<<"$WOUT"; } \
  && ok "watcher DONE output includes the worker warnings" || bad "warnings not delivered rc=$WRC out=$WOUT"

echo "== pre-lease loser: previous launch's canonical stderr labeled UNATTRIBUTED =="
# The exit-10 loser never owned the canonical sidecars; a leftover warning
# from the previous successful launch must not be presented as the loser's.
rm -rf "$SD"; mkdir -p "$SD"
printf 'WARN: from the previous launch\n' > "$SD/p8.detach-stderr"
# A held acquisition MUTEX (not a lease): the launcher's fast-fail pre-check
# only sees .active, so the refusal comes from the CHILD — exercising the
# early-exit path whose canonical-stderr tail needs the unattributed label.
sleep 30 & P8OWNER=$!
mkdir -p "$SD/p8.active.lock"
printf '%s' "$P8OWNER" > "$SD/p8.active.lock/owner"
run p8 --detach
{ [[ "$RC" -eq 10 ]] && grep -q 'latest thread stderr' "$T/err" && grep -q 'previous/concurrent' "$T/err"; } \
  && ok "loser's report labels the canonical stderr as unattributed" || bad "attribution label missing (rc=$RC err=$(cat "$T/err"))"
[[ "$(cat "$SD/p8.detach-stderr")" == "WARN: from the previous launch" ]] \
  && ok "loser did not truncate the canonical stderr" || bad "canonical stderr clobbered by the loser"
kill "$P8OWNER" 2>/dev/null; wait "$P8OWNER" 2>/dev/null
rm -rf "$SD/p8.active.lock"

echo "== watcher pid-mismatch: sidecars labeled as latest-thread state, not the watched pid's =="
printf 'pid=999998\nrc=0\n' > "$SD/p8.detach-status"
sleep 0.2 & P8DEAD=$!; wait "$P8DEAD" 2>/dev/null
WOUT="$(bash "$WATCH" p8 "$P8DEAD" 0 2>&1)"; WRC=$?
{ [[ "$WRC" -eq 4 ]] && grep -q 'may not belong to pid' <<<"$WOUT"; } \
  && ok "UNKNOWN output disclaims sidecar attribution" || bad "no attribution note (rc=$WRC out=$WOUT)"

echo "== model and effort stay with the thread =="
FAKE_CODEX_ARGV="$T/prof1.argv" run prof --model m-first --effort high
A1="$(tr '\0' '\n' < "$T/prof1.argv")"
[[ "$RC" -eq 0 && "$(next_after "$A1" -m)" == m-first ]] && ok "first dispatch uses the named model" || bad "first model argv: $A1"
grep -qx 'model=m-first' "$SD/prof.profile" 2>/dev/null && grep -qx 'effort=high' "$SD/prof.profile" \
  && ok "the thread records its model and effort" || bad "profile: $(cat "$SD/prof.profile" 2>/dev/null)"
FAKE_CODEX_ARGV="$T/prof2.argv" run prof
A2="$(tr '\0' '\n' < "$T/prof2.argv")"
[[ "$RC" -eq 0 && "$(next_after "$A2" -m)" == m-first && "$A2" == *"model_reasoning_effort=high"* ]] \
  && ok "a resume without flags keeps the thread's model and effort" || bad "resume argv: $A2"
FAKE_CODEX_ARGV="$T/prof3.argv" run prof --model m-second
grep -q "changes model from m-first to m-second" "$T/err" \
  && ok "an explicit model change is announced" || bad "no change notice: $(cat "$T/err")"
[[ "$(wc -l < "$SD/prof.usage.jsonl" | tr -d ' ')" -eq 3 ]] \
  && ok "every completed round is kept in the usage journal" || bad "usage journal lines: $(wc -l < "$SD/prof.usage.jsonl" 2>/dev/null)"
FAKE_CODEX_ARGV="$T/prof4.argv" fresh prof
A4="$(tr '\0' '\n' < "$T/prof4.argv")"
[[ "$RC" -eq 0 && "$A4" != *m-second* && "$A4" != *m-first* ]] \
  && ok "a reset thread starts without the old profile" || bad "argv after a reset: $A4"

echo "== diagnostic tails printed to the caller mask credentials =="
RED_OUT="$(printf 'ERROR: 401 Incorrect API key provided: sk-svcacctABCDEFGHIJKLfvMA\nAuthorization: Bearer abcdefghijklmnop123\nkeep this line\n' | bash "$(dirname "$DRIVER")/redact.sh")"
[[ "$RED_OUT" != *ABCDEFGHIJKL* && "$RED_OUT" != *abcdefghijklmnop123* && "$RED_OUT" == *"keep this line"* && "$RED_OUT" == *"sk-svcacc…[redacted]"* ]] \
  && ok "keys and bearer tokens are masked, other lines kept" || bad "redaction: $RED_OUT"
for f in codex-thread.sh detach-watch.sh; do
  if grep -n 'tail -c 4096' "$(dirname "$DRIVER")/$f" | grep -qv 'redact.sh'; then
    bad "$f prints an unredacted diagnostic tail"
  else
    ok "$f redacts every printed diagnostic tail"
  fi
done

echo "== a reset retires the thread's profile and usage for the next resume too =="
FAKE_CODEX_ARGV="$T/pr1.argv" run prnew --model m-old --effort high
FAKE_CODEX_ARGV="$T/pr2.argv" fresh prnew
FAKE_CODEX_ARGV="$T/pr3.argv" run prnew
A3="$(tr '\0' '\n' < "$T/pr3.argv")"
[[ "$RC" -eq 0 && "$A3" != *m-old* && "$A3" != *model_reasoning_effort=high* ]] \
  && ok "a resume after it does not bring the old model back" || bad "resume after a reset argv: $A3"
[[ "$(wc -l < "$SD/prnew.usage.jsonl" | tr -d ' ')" -eq 2 ]] \
  && ok "the new lifecycle's usage journal starts fresh" || bad "usage lines after a reset: $(wc -l < "$SD/prnew.usage.jsonl" 2>/dev/null)"

echo "== credentials inside serialized JSON diagnostics are masked =="
ESC_OUT="$(printf '{"type":"error","message":"{\\"error\\":{\\"api_key\\":\\"SYNTHETIC_CREDENTIAL_123456789\\",\\"token\\": \\"another-secret-value-99\\"}}"}\n' | bash "$(dirname "$DRIVER")/redact.sh")"
[[ "$ESC_OUT" != *SYNTHETIC_CREDENTIAL* && "$ESC_OUT" != *another-secret-value* && "$ESC_OUT" == *'\"api_key\":\"[redacted]'* ]] \
  && ok "escaped api_key and token values are masked" || bad "escaped redaction: $ESC_OUT"

echo "== a resume reads the thread profile under the lease, not before it =="
# Pause the resumer at stdin. The new session's model must win after the reset.
rm -rf "$SD"; mkdir -p "$T/racebin"
cat > "$T/racebin/cat" <<'SHIM'
#!/bin/bash
if [ "$#" -eq 0 ]; then : > "$RACE_READY"; fi
exec /bin/cat "$@"
SHIM
chmod +x "$T/racebin/cat"
run race --model old-model
rm -f "$T/race.ready" "$T/race.done"
RACE_READY="$T/race.ready" FAKE_CODEX_ARGV="$T/race-b.argv" PATH="$T/racebin:$PATH" \
  bash "$DRIVER" race < <(while [[ ! -e "$T/race.done" ]]; do sleep 0.05; done; echo reply) >/dev/null 2>"$T/race-b.err" &
RACE_B=$!
for _ in $(seq 200); do [[ -e "$T/race.ready" ]] && break; sleep 0.05; done
[[ -e "$T/race.ready" ]] && ok "resumer reached its prompt read" || bad "resumer never reached its prompt read"
fresh race --model new-model
: > "$T/race.done"
wait "$RACE_B"; RACE_RC=$?
race_argv="$(tr '\0' '\n' < "$T/race-b.argv")"
[[ "$RACE_RC" -eq 0 && "$(next_after "$race_argv" '-s')" == read-only ]] \
  && ok "the resume of a concurrently recreated read-only thread keeps -s read-only" \
  || bad "raced resume argv (rc=$RACE_RC): $race_argv"
[[ "$(next_after "$race_argv" '-m')" == new-model ]] && grep -qx 'model=new-model' "$SD/race.profile" \
  && ok "the raced resume uses the new model" || bad "profile after race: $(cat "$SD/race.profile")"

echo "== --oneshot skips the advisory guard and leaves a reserved thread untouched =="
# Against a pending claim that dispatch.sh's preflight would refuse.
ROOT_PLUGIN="${DRIVER%/scripts/codex-thread.sh}"
for cmd in ask plan review thread; do
  recipe="$(awk '/^```bash|^   ```bash/{body=1;next} body && /```/{exit} body' "$ROOT_PLUGIN/commands/$cmd.md")"
  rm -rf "$SD"; mkdir -p "$SD"
  printf 'status=PENDING\n' > "$SD/rsv.review-state"
  before="$(ls -A "$SD")"
  for ephemeral in '' 1; do
    OUT="$(cd "$REPO" && CLAUDE_PLUGIN_ROOT="$ROOT_PLUGIN" THREAD=rsv ONESHOT="$ephemeral" QUESTION=q PROMPT=q \
      bash -c "$recipe" 2>"$T/err")"; RC=$?
    if [ -z "$ephemeral" ]; then
      [[ "$RC" -eq 10 ]] && ok "$cmd refuses the reserved name" || bad "$cmd persistent rc=$RC"
    else
      [[ "$RC" -eq 0 && "$OUT" = FAKE_REPLY && "$(ls -A "$SD")" = "$before" ]] \
        && ok "$cmd forwards --oneshot and leaves the reserved thread intact" || bad "$cmd oneshot rc=$RC out=$OUT"
    fi
  done
done

summary
