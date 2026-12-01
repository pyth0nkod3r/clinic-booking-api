#!/usr/bin/env bash
# =====================================================================================
# scripts/release-check.sh - deeper pre-release assurance pass (run 20261130-tdd-adoption)
#
# WHAT THIS IS
#   A superset of "done". Phase 1 runs the fast gate (scripts/check.sh) unchanged, so a
#   release pass always contains the definition of done. Phases 2 and 3 are the two
#   slower passes CONSTITUTION.md §6 deliberately keeps out of the fast gate:
#     2. Schemathesis OpenAPI contract fuzzing against the real ASGI app, over a real
#        socket, backed by the scratch Postgres cluster.
#     3. Sample-based mutmut mutation testing of the pure functions in api/.
#   Budget: about 10 minutes on the target device (phone, 3.6 GB, no Docker). Every slow
#   phase has an explicit wall-clock budget, an example budget and a request timeout.
#
# USAGE
#   bash scripts/release-check.sh [options]
#     -h | --help            print this header and exit
#     --only LIST            comma list of fast,contract,mutation (default: all three)
#     --skip-contract        shorthand for --only fast,mutation
#     --skip-mutation        shorthand for --only fast,contract
#     --contract-budget N    integer seconds per Schemathesis pass (--max-time);
#                            on-device default 60. Deep idle-device run: add
#                            --deep-contract --contract-budget 600 (see RC-BOUNDED).
#     --max-examples N       integer examples per operation, pass A          [default 10]
#     --max-examples-bookings N  the same bound for the POST /bookings pass B [default 10]
#     --deep-contract        opt-in: also run Schemathesis' open-ended random
#                            fuzzing phase; for an otherwise idle device, budget 600+
#     --mutation-budget N    wall-clock cap for the whole mutation phase   [default 420]
#     --mutation-children N  parallel mutmut workers (memory-bound)        [default 3]
#     --mutation-score N     minimum percent of judged mutants killed      [default 90]
#     --port N               scratch uvicorn port, default 8137 (next free one is used)
#     --accept-baseline      write this run's contract failures into
#                            .release-schemathesis-baseline.json (operator-only decision)
#     --no-baseline          ignore an existing baseline file
#   Exit status: 0 only when every selected phase passes, non-zero on any genuine failure.
#
# HARD RULES THIS SCRIPT OBEYS
#   - Never reads .env. It exports its own scratch API_KEY, so the app's constant-time
#     key comparison is exercised against a value the script itself chose.
#   - No Docker. Postgres only: the scratch cluster, reached through the single DSN rule
#     in tests/dsn_env.py, the same precedence scripts/check.sh uses, probed with
#     pg_isready before anything touches the app.
#   - uv for python work; the fast-gate tools are run exactly as scripts/check.sh runs them.
#   - scripts/check.sh and every repo test are executed, never edited.
#   - No git write commands.
#
# RATE LIMITER: WHAT IS CONSTRAINED AND WHY (the limiter itself is NOT weakened)
#   api/server.py implements level 5: five booking attempts per *email* in a rolling 60
#   seconds, answered with 429 + Retry-After (asserted in tests/test_booking_flows.py).
#   A fuzzer firing hundreds of bodies at POST /bookings trips it legitimately. The
#   limiter is left untouched and the fuzzing is shaped around it:
#     - Pass A "strict" covers every operation except POST /bookings and POST /reset with
#       the full check set including status_code_conformance. No rate-limited operation is
#       in this pass, so 429 cannot distort it.
#     - Pass B covers POST /bookings alone, with --rate-limit auto so Schemathesis obeys every
#       Retry-After it is given, and with the FULL check set including status_code_conformance.
#       The concession U4 needed is retired (CRITIC-U5 finding 2): U5 publishes 429 + Retry-After
#       in components/responses (TooManyRequests) and documents it on POST /bookings, so a
#       legitimate 429 is a documented status and conformance now proves the limiter instead of
#       excusing it. Nothing about the limiter itself changed - rate-limit auto still honours
#       every Retry-After, which is what keeps the pass inside its budget.
#     - POST /reset is excluded from both passes: it truncates and re-seeds every table,
#       destroying the state every other operation is being checked against. It is
#       auth-guarded and covered by the repo suite.
#   Both exclusions are echoed in the phase summary so a reader never has to guess.
#
# MUTATION SAMPLE: WHAT IS SAMPLED AND WHY
#   Full-file mutation of api/server.py would mean roughly a thousand mutants, each one a
#   pytest run against Postgres - hours on this phone. The sample is therefore pure,
#   side-effect-free functions only, extracted verbatim with ast.get_source_segment
#   (byte-identical source, so a mutant means what it says) into one sample module per
#   source file, so every mutant is attributable to the file it came from:
#     api/server.py    -> sample/booking_pure.py: iso, row_to_booking, row_to_slot, sha256,
#                         constant_time_eq, clean_str, encode_cursor, decode_cursor, and the
#                         ApiError they raise.
#     api/textguard.py -> sample/textguard_pure.py: CONTROL_CHARS_RE and control_char_in, the
#                         boundary detector behind every control-character rejection, which no
#                         mutant had ever judged (CRITIC-U5 finding 5).
#   That set carries the security- and contract-relevant logic: key comparison, cursor
#   encode/decode, input cleaning, response serialisation, and the input boundary itself.
#   The sample is run in a scratch tree (scripts/release-samples/) so the repo's source and
#   tests are never mutated or collected. This sample generates 128 mutants (121 before
#   U5-FIX added api/textguard.py); at roughly
#   2.5 s per mutant on this phone that is about 5 minutes, which is why the phase has a
#   420 s cap and an explicit worker count (--max-children 3).
#   Gate: the pass must judge every mutant it generated (an unfinished mutation run proves
#   nothing) and must kill at least --mutation-score percent of the judged ones. Survivors
#   are never silently accepted: their ids are written to .release-work/mutmut/survived.txt
#   for a human to classify (behaviour change -> test gap or real defect; provably
#   equivalent -> recorded as equivalent in the unit status note).
#   Honest limit: the async DB handlers are NOT mutation-tested by this pass; extending the
#   sample to them needs a Postgres-backed runner and a bigger budget than a phone has.
#
# DEVICE TOOLING DEPENDENCY (documented, workspace-level, not a project dependency)
#   mutmut 3.9 needs CPython multiprocessing. This proot container has no /dev/shm and
#   cannot create one, so named semaphores (sem_open -> ENOENT) and the multiprocessing
#   heap both fail. The mutation phase therefore uses the workspace shim pair:
#     LD_PRELOAD=/workspace/.tools/posixsem/sem_shim.so  (flock-backed named semaphores)
#     PYTHONPATH=<scratch> with scripts/release-samples/sitecustomize.py (heap temp dir)
#   If the shim is missing the mutation phase reports BLOCKED with the exact evidence
#   instead of pretending the pass happened.
#
# CONTRACT PHASE INFRASTRUCTURE ISOLATION (RC-HYGIENE, run 20261130-tdd-adoption)
#   Proven problem: two Schemathesis invocations sharing one scratch database and one
#   shared uvicorn log let a scratch-postmaster collapse (proot /dev/shm gap:
#   "could not map shared memory segment", "unexpected postmaster exit", then
#   ConnectionDoesNotExistError / ConnectionRefusedError through the app's catch-all)
#   masquerade as genuine contract failures.
#   The contract phase now:
#   - provisions a per-invocation database <test-db>_rc_<pid> on the loopback scratch
#     cluster through the cluster-admin path (runuser -u pgtest + createdb/psql/dropdb,
#     the same admin path pg-local.sh's ensure_db uses), seeds it through the app's own
#     POST /reset, and drops it in the exit trap (success, failure and Ctrl-C). Two
#     invocations or phases never share one database; if provisioning is impossible the
#     phase reports BLOCKED, never FAIL and never a shared-database fallback.
#   - gives each Schemathesis pass its own uvicorn and its own log
#     (.release-work/uvicorn-passA.log, .release-work/uvicorn-passB.log).
#   - runs pg_isready before and after each pass; all four results print in the
#     phase summary.
#   - classifies a pass as BLOCKED only on the narrow infrastructure signature: the
#     server log contains ConnectionDoesNotExistError, ConnectionRefusedError,
#     "could not map shared memory" or "unexpected postmaster exit", OR the post-pass
#     pg_isready fails. The triggering evidence lines are printed. BLOCKED is never a
#     pass: the script exits 3 (distinct from 0=PASS and 1=FAIL) and the summary
#     instructs a re-run. Failures with no infra signature stay FAIL.
#
# COMPLETION EVIDENCE: WHAT THIS GATE CAN AND CANNOT CERTIFY (RC-GATE-HONEST3)
#   The contract phase produces two kinds of evidence per pass and they are kept apart.
#   COVERAGE evidence is measured from this invocation's own uvicorn access log: the status
#   codes genuinely served, the distinct (method, path, status) tuples, against the declared
#   floors below. COMPLETION evidence is the pass's JSON report snapshot (stop_reason plus its
#   statistics), cross-checked against that same access log.
#   What the completion check CAN certify:
#     - the snapshot was written after this pass's start marker, and no other report was written
#       after the snapshot was taken;
#     - the report's statistics are mutually consistent: several named statistics (generated
#       cases, operations total/selected/tested, failure counts, per-operation valid-rate
#       records, running time) that agree with one another, not a single number;
#     - those statistics are consistent with this invocation's independently collected access
#       log, and that log carries at least CORROBORATION_MIN_LOG logged responses on its own.
#   What it CANNOT certify: PROVENANCE. Every report file is written on this filesystem by the
#   same user that runs this script, and the access-log response count is readable by that same
#   user. A writer willing to compose a complete, internally consistent report - copying the
#   live log count into its own statistics - satisfies every completion rule above. Same-user
#   file evidence cannot show who wrote a file, nor that this invocation caused the traffic a
#   report describes. So no output of this script claims a report was produced by this
#   invocation: an accepted report is described as CONSISTENT WITH this invocation's access log.
#   A genuine provenance barrier (a location only the pass itself can write, or a source the
#   writer cannot observe in time) is a separate unit and is not faked here. Corroboration raises
#   the cost of fabrication; it does not make fabrication impossible, and the gate says so.
#   Consequence for verdicts: file evidence can only REFUSE a pass. A missing, stale, refused,
#   truncated, internally inconsistent or log-disagreeing report never contributes to a PASS. One
#   refusal is deliberately asymmetric: the access-log band [generated, generated*3+10] rejects a
#   pass whose log holds FEWER responses than the report's generated cases, which can cost an
#   honest pass a PASS but can never grant a dishonest one, and loosening it is not authorised.
# =====================================================================================
set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO" || exit 2

SCRATCH="$REPO/.release-work"
MUTDIR="$SCRATCH/mutmut"
ST_REPORT="$SCRATCH/schemathesis-report"
BASELINE="$REPO/.release-schemathesis-baseline.json"
SEM_SHIM="/workspace/.tools/posixsem/sem_shim.so"
SEM_STATE="/workspace/.tools/posixsem/state"
PG_LOCAL_PID=""
PG_LOCAL_LOG="$SCRATCH/pg-local.log"

# Contract-phase isolation state (RC-HYGIENE)
RC_DB=""                  # per-invocation contract database, <test-db>_rc_<pid>; assigned once in the phase body
RC_DB_CREATED=0
CONTRACT_BLOCKED=0
SERVER_LOG=""
# Per-invocation verdict state (RC-FIX, gate 1/6): functions never set globals. Probe
# results and pass verdicts are written to files under .release-work and read back, so
# there is no hidden channel between a helper and the summary.
PASS_STATUS_A=""; PASS_STATUS_B=""       # ok|blocked|fail, read from $SCRATCH/pass{A,B}.status
ELAPSED_A=""; ELAPSED_B=""               # per-pass wall clock (RC-COMPLETE); empty when a
                                        # pass never ran (blocked/seed), so no fake evidence
LIVENESS_PRE_A=""; LIVENESS_POST_A=""; LIVENESS_PRE_B=""; LIVENESS_POST_B=""
RC_A=""; RC_B=""
OPID_BOOKINGS=""; OPID_RESET=""
BLOCKED_SIG='ConnectionDoesNotExistError|ConnectionRefusedError|could not map shared memory|unexpected postmaster exit'

PHASES="fast,contract,mutation"
CONTRACT_BUDGET=60
MAX_EXAMPLES_A=10                      # RC-BOUNDED on-device bound: coverage comes from the
MAX_EXAMPLES_B=10                      # terminating examples+coverage phases, not from time
CONTRACT_PHASES="examples,coverage"    # --deep-contract adds the open-ended fuzzing phase

# DECLARED PER-PASS COVERAGE FLOORS (RC-GATE-HONEST: gate 11 verdict validity + gate 8
# honesty). A PASS must say WHAT IT TOUCHED, not only that it finished without a
# violation. These floors are evaluated from data the gate ALREADY computes - the uvicorn
# access log of that pass's own scratch server (status codes and distinct
# (method, path, status) tuples) - and enforced in the script: a pass that completes
# cleanly but does not meet its floor is FAIL (incomplete: coverage floor unmet), never
# PASS. Nothing here invents coverage: an unreadable access log certifies nothing.
#
# Pass A - the read surface: every operation except POST /reset and POST /bookings.
#   FLOOR_A_CODES="200 400 404 405"
#     200  a documented read genuinely answered (GET /slots, GET a booking)
#     404  an unknown id/slot is refused, never invented
#     405  the method guard answers a wrong method on a real path
#     400  a malformed path/query parameter is refused
#   FLOOR_A_TUPLES=6  at least 6 distinct (method, path, status) combinations, so a wall
#     of 405 probes against one path cannot pass as coverage of the read surface.
#   Today pass A meets this floor (200/400/404/405 all observed): the read surface really
#   is exercised. It says nothing at all about the write path.
#
# Pass B - POST /bookings, documented status surface 201/400/404/409/422/429.
#   FLOOR_B_CODES="201 409 422"
#     201  a booking can be created AND its 2xx body passes response_schema_conformance
#     409  the duplicate/conflict rule answers
#     422  an invalid body is refused by the schema
#     These three are the entire point of the write path. They are currently UNREACHABLE
#     on this device: Schemathesis' coverage phase reports "Missing test data" for
#     POST /bookings, so pass B only ever answers GET-shaped probes (200/400/404/405).
#     Valid seeded booking payloads (OpenAPI examples or a generation hook) belong to the
#     payload-seeding unit - an api/ + fixtures change that is OFF LIMITS here. Until that
#     unit lands, pass B CANNOT meet this floor, and the honest default verdict of this
#     gate is FAIL (incomplete: coverage floor unmet), exit 1 - not PASS. A floor lowered
#     to what the shallow run happens to reach would only re-license the shallow PASS.
#   429 is observed and printed but deliberately NOT floored in the contract phase:
#     provoking it needs more than five attempts for one email inside a rolling 60 s and
#     pass B runs with --rate-limit auto, which then sleeps out every Retry-After inside
#     the budget. The limiter's 429 + Retry-After behaviour is asserted in the fast gate
#     (tests/test_booking_flows.py, run unchanged in phase 1), so it is covered - just
#     not by this phase.
# RC-GATE-HONEST2: per-code minimums + proportion floors.
FLOOR_A_CODES="200 400 404 405"
FLOOR_A_TUPLES=6
FLOOR_A_MIN="200=5 400=1 404=1"
FLOOR_A_NON405=8
FLOOR_A_405_SHARE_MAX=80
FLOOR_B_CODES="201 409 422"
FLOOR_B_TUPLES=3
FLOOR_B_MIN="201=1 409=1 422=1"
# RC-GATE-HONEST3: absolute corroboration floors, NEITHER derived from the report (the prior
# rule anchored both ends of its tolerance on the report's own number, so a fabricator could
# pick that number to satisfy it). Genuine measured runs at this commit: pass A generated=37
# against 42 access-log responses; pass B generated=8 against 12. Both floors sit far below a
# genuine run and above the trivial: a report claiming fewer than CORROBORATION_MIN_REPORT_CASES
# generated cases, or a pass whose own server logged fewer than CORROBORATION_MIN_LOG responses,
# is never corroborated whatever the other source claims. Hard-coded literals - no option or
# environment variable widens them.
CORROBORATION_MIN_REPORT_CASES=5
CORROBORATION_MIN_LOG=6
MUTATION_BUDGET=420
MUT_CHILDREN=3
MUT_SCORE=90
PORT=8137
USE_BASELINE=1
ACCEPT_BASELINE=0

usage() {
  sed -n '/^# ===/,/^# ====/p' "$0" | sed 's/^# \{0,1\}//'
}

require_int() {
  # gate 4 (RC-BOUNDED, critic finding 3): --contract-budget/--mutation-budget feed an
  # integer [ -ge ] comparison and timeout $(( budget + 30 )); a non-integer degenerates
  # both. Refuse at parse time with an explicit message instead.
  case "${2-}" in
    ''|*[!0-9]*) echo "option $1 requires a non-negative integer value, got '${2-}' (see --help)" >&2; exit 2 ;;
  esac
}

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --only) PHASES="$2"; shift 2 ;;
    --skip-contract) PHASES="fast,mutation"; shift ;;
    --skip-mutation) PHASES="fast,contract"; shift ;;
    --contract-budget) require_int "$1" "${2-}"; CONTRACT_BUDGET="$2"; shift 2 ;;
    --mutation-budget) require_int "$1" "${2-}"; MUTATION_BUDGET="$2"; shift 2 ;;
    --max-examples) require_int "$1" "${2-}"; MAX_EXAMPLES_A="$2"; shift 2 ;;
    --max-examples-bookings) require_int "$1" "${2-}"; MAX_EXAMPLES_B="$2"; shift 2 ;;
    --deep-contract) CONTRACT_PHASES="examples,coverage,fuzzing"; shift ;;
    --mutation-children) MUT_CHILDREN="$2"; shift 2 ;;
    --mutation-score) MUT_SCORE="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --accept-baseline) ACCEPT_BASELINE=1; shift ;;
    --no-baseline) USE_BASELINE=0; shift ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
done

want() { case ",${PHASES}," in *",$1,"*) return 0 ;; esac; return 1; }

PYVENV="$REPO/.venv"
ST_BIN="$PYVENV/bin/schemathesis"
MUT_BIN="$PYVENV/bin/mutmut"
UVICORN_BIN="$PYVENV/bin/uvicorn"

SERVER_PID=""
R_FAST="skipped"
R_CONTRACT="skipped"
R_MUTATION="skipped"
OVERALL=0
T_START=$(date +%s)

stop_server() {
  if [ -n "$SERVER_PID" ] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill -TERM "$SERVER_PID" 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$SERVER_PID" 2>/dev/null || break
      sleep 0.5
    done
    kill -KILL "$SERVER_PID" 2>/dev/null
    wait "$SERVER_PID" 2>/dev/null
    echo "uvicorn (pid $SERVER_PID, log ${SERVER_LOG:-unknown}) stopped"
    SERVER_PID=""
  fi
}

drop_contract_db() {
  # Runs from the EXIT/INT/TERM trap, so success, failure and Ctrl-C all drop it.
  if [ "$RC_DB_CREATED" -eq 1 ] && [ -n "$RC_DB" ]; then
    RC_DB_CREATED=0
    if runuser -u pgtest -- dropdb -h 127.0.0.1 -p 5433 "$RC_DB" 2>/dev/null; then
      echo "isolation: dropped per-invocation contract database $RC_DB"
    else
      echo "isolation: could not drop $RC_DB (cluster unavailable) - remove it with: runuser -u pgtest -- dropdb -h 127.0.0.1 -p 5433 $RC_DB"
    fi
  fi
}

cleanup() {
  stop_server
  drop_contract_db
  if [ -n "$PG_LOCAL_PID" ] && kill -0 "$PG_LOCAL_PID" 2>/dev/null; then
    kill -TERM "$PG_LOCAL_PID" 2>/dev/null
    sleep 2
    echo "scratch Postgres (pid $PG_LOCAL_PID) stopped - knowledge/local-postgres.md: on demand, never kept running"
  fi
  rm -rf "$SEM_STATE" 2>/dev/null
}
trap cleanup EXIT INT TERM

mkdir -p "$SCRATCH"

# ---- contract-phase helpers (RC-HYGIENE) --------------------------------------------
# One server per Schemathesis pass, one log per server.
start_server() {
  SERVER_LOG="$1"
  # RC-BOUNDED: info level so the uvicorn access log records the status codes genuinely
  # served - print_pass_coverage reports them (warning level suppressed the access log).
  ( cd api && exec "$UVICORN_BIN" server:app --host 127.0.0.1 --port "$PORT" --log-level info ) \
    > "$SERVER_LOG" 2>&1 &
  SERVER_PID=$!
  local ready=0
  for _ in $(seq 1 40); do
    if curl -sf -o /dev/null "http://127.0.0.1:$PORT/openapi.json"; then ready=1; break; fi
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.5
  done
  [ "$ready" -eq 1 ]
}

# pg_isready against the per-invocation database, recorded under a checkpoint label
# (preA/postA/preB/postB): $SCRATCH/liveness-<label>.status holds up|down and
# .liveness-<label>.txt holds the raw output. Exit status is pg_isready's own, so a
# caller can branch on it; nothing is returned through a global.
probe_liveness() {
  local label="$1" msg rc
  msg="$(pg_isready -h "$PG_HOST" -p "$PG_PORT" -U "$PG_USER" -d "$RC_DB" -t 10 2>&1)"
  rc=$?
  printf '%s\n' "$msg" > "$SCRATCH/liveness-$label.txt"
  if [ $rc -eq 0 ]; then printf 'up\n' > "$SCRATCH/liveness-$label.status"; else printf 'down\n' > "$SCRATCH/liveness-$label.status"; fi
  echo "  liveness probe: $msg"
  return $rc
}

# Main-body branch verdict for a pass that never got to run: prints the line and records
# it in the same place classify_contract_pass / classify_seed write.
record_blocked() {
  printf 'pass %s: BLOCKED (%s)\n' "$1" "$2"
  printf 'blocked\n' > "$SCRATCH/pass$1.status"
}

# BLOCKED only on the narrow infrastructure signature (server-log match or a failed
# post-pass pg_isready); everything else with a nonzero exit stays a genuine FAIL.
# Verdict goes to $SCRATCH/pass<name>.status (no PASS_STATUS global); evidence goes to
# stdout. The post-pass liveness value and message come from that pass's probe record.
read_verdict() {
  # Fail-closed verdict reader: only the exact vocabulary ok|blocked|fail is accepted. An
  # absent, unreadable, empty or unknown verdict file names the pass and the file and is
  # treated as BLOCKED - it can never contribute to a PASS.
  local pass="$1" value
  value="$(cat "$SCRATCH/pass$pass.status" 2>/dev/null)"
  case "$value" in ok|blocked|fail) printf '%s' "$value"; return 0 ;; esac
  if [ -e "$SCRATCH/pass$pass.status" ]; then
    echo "verdict reader: pass $pass UNVERIFIED - verdict file $SCRATCH/pass$pass.status is unreadable, empty, or holds an unknown value (vocabulary: ok/blocked/fail) - treated as BLOCKED, never as a pass" >&2
  else
    echo "verdict reader: pass $pass UNVERIFIED - verdict file $SCRATCH/pass$pass.status is absent - treated as BLOCKED, never as a pass" >&2
  fi
  printf 'blocked'
  return 1
}

# RC-COMPLETE (critic RC-FIX2 finding 1): rc 0 alone is NOT completeness. Schemathesis
# self-terminates inside --max-time and exits 0 with an ordinary summary, so a truncated
# pass is indistinguishable from a finished one by exit code (evidence: a --contract-budget
# 5 run ended 5.01-5.02s per pass, exit 0, and reported PASS). The completeness rule is
# per-pass wall clock: elapsed >= CONTRACT_BUDGET => FAIL (incomplete), regardless of rc.
# Completeness marker that WAS observed in both states (measured from the JSON reports this
# script itself writes, .release-work/schemathesis-report/<pass>/json-*.json): schemathesis
# records "stop_reason": "max_time" on every run cut off by --max-time, and "completed" /
# "failure_limit" on runs that stopped for a real reason. "complete" is not usable - it is
# true even at the cap. RC-BOUNDED (critic finding 1) reorders the signals: a parseable
# stop_reason in {completed, failure_limit} is the completeness evidence and the pass is
# complete; max_time is the same evidence read the other way; the wall clock is a refusal-only
# fallback for runs with no parseable report, and a missing report never certifies completion.
# Read that as "what the report says", not "who wrote it": stop_reason is a claim the snapshot
# makes about the run it describes, corroborated (never proven) against this invocation's access
# log - see COMPLETION EVIDENCE above. The tee'd
# uvicorn log carries no such marker (verified:
# no time-limit string appears in any run log), so none is invented for it.
# gate 11 (RC-GATE-HONEST, critic finding 2): a pass's report directory is cleared at that
# pass's entry and the gate plants .pass-start afterwards. The classifier accepts a completion
# report only when its mtime is strictly later than that marker, so neither a report left by an
# earlier run nor a hand-written {"stop_reason":"completed"} planted before the run can certify
# a pass. RC-GATE-HONEST3 states the limit plainly: this is a FRESHNESS filter, not authorship
# proof. A file written after the marker by anyone with write access to this directory passes
# the filter; what decides such a report is the corroboration rule below, and even that can only
# test consistency, never origin.
reset_report_dir() {
  local sub="$1"
  local dir="$ST_REPORT/$sub"
  rm -rf "$dir"
  mkdir -p "$dir"
  printf '%s\n' "$(date +%s)" > "$dir/.pass-start"
  echo "evidence: cleared $dir and planted .pass-start (freshness filter for pass $sub: a report not written after this marker is refused outright; a report written after it is treated as corroboration material only, never as proof of origin)"
}

# RC-GATE-HONEST2 snapshot_report. RC-GATE-HONEST3 notes the property this snapshot relies on
# and the limit it exposes: the copy's own mtime is later than its source's, so the plant
# detector below compares later-writings against the snapshot, not against the original file -
# a plant written before the snapshot is snapshotted with it. That is why the snapshot alone is
# never treated as evidence of origin; only the statistics inside it are checked.
snapshot_report() {
  local sub="$1" newest lock
  newest="$(ls -1t "$ST_REPORT/$sub"/*.json 2>/dev/null | head -1)"
  if [ -z "$newest" ]; then
    echo "pass evidence: no report JSON in $ST_REPORT/$sub at snapshot time - nothing to corroborate"
    return 1
  fi
  lock="$ST_REPORT/$sub/.locked-$(date +%s%N).json"
  if cp "$newest" "$lock" 2>/dev/null; then
    chmod 444 "$lock" 2>/dev/null || true
    echo "evidence snapshot: $lock (read-only copy of $newest taken the moment this pass returned; the classifier reads only this snapshot)"
  else
    echo "pass evidence: could not snapshot $newest"
    return 1
  fi
}

# RC-GATE-HONEST3: two helpers, one job each - report_statistics extracts the statistic block a
# report claims, corroborate_completion decides whether that block is corroborated by this
# invocation's independently collected uvicorn access log. Fail closed: a missing statistic, an
# internal inconsistency, a missed absolute floor, or disagreement with the log => UNCORROBORATED.
#
# WHAT IS CHECKED (in order)
#   1. Multiple named statistics, all present and all plain integers: test_cases.generated,
#      operations.total/selected/tested, test_cases.with_failures/unique_failures, the number of
#      operations carrying valid-rate records, the cases summed over those records, len(failures),
#      and a positive running_time. A report carrying a single number is refused outright: its
#      statistics must corroborate one another before anything is compared with the log.
#   2. Internal consistency: total >= selected >= tested >= 1; valid-rate operations >= 1 and no
#      more than the tested operations; their case total >= one case per recorded operation and
#      no more than the report's own generated total; with_failures >= unique_failures and the
#      failures list at least as long as unique_failures.
#   3. Absolute floors, neither one derived from the report: CORROBORATION_MIN_REPORT_CASES on
#      the generated statistic and CORROBORATION_MIN_LOG on the response count this gate counted
#      from the access log itself.
#   4. Cross-source consistency, tolerance unchanged: log responses lie in
#      [generated, generated*3+10]. The band is intentionally ONE-SIDED (RC-GATE-HONEST4, critic
#      finding 3): a log with FEWER responses than the report's generated cases is refused even
#      for an honest pass. That asymmetry can only ever cost a PASS, never grant a false one, so
#      it is kept; loosening the lower side is not authorised.
#
# WHAT THIS CAN CERTIFY: consistency - the snapshot's numbers hang together and agree with the
# traffic this invocation's access log recorded, and the snapshot was written inside this pass's
# window. WHAT IT CANNOT CERTIFY: provenance - the report is a file in this same user's
# filesystem and the log count is readable by that user, so a writer willing to compose a full,
# internally consistent report copying that count satisfies every rule above. Nothing here proves
# who wrote the file, and no message below claims origin. Making fabrication more expensive is a
# side effect, not the deliverable.
report_statistics() {
  # One parameter: a report path. stdout is either
  #   STATS <generated> <ops_total> <ops_selected> <ops_tested> <valid_ops> <valid_cases>
  #         <with_failures> <unique_failures> <failures_len>
  # or MISSING <name>[ <name>...] when a required statistic is absent or is not a plain integer.
  # Extraction only: the rules are applied by the caller, in shell, where they are readable.
  python3 - "$1" 2>/dev/null <<'PYEOF'
import json
import sys

REQUIRED = (
    ("generated", ("test_cases", "generated")),
    ("operations_total", ("operations", "total")),
    ("operations_selected", ("operations", "selected")),
    ("operations_tested", ("operations", "tested")),
    ("with_failures", ("test_cases", "with_failures")),
    ("unique_failures", ("test_cases", "unique_failures")),
)

def plain_int(document, path):
    node = document
    for key in path:
        if not isinstance(node, dict) or key not in node:
            return None
        node = node[key]
    if isinstance(node, bool) or not isinstance(node, int):
        return None
    return node

try:
    document = json.load(open(sys.argv[1]))
except Exception:
    print("MISSING unreadable_json")
    raise SystemExit

missing = []
stats = {}
for label, path in REQUIRED:
    value = plain_int(document, path)
    if value is None:
        missing.append(label)
    stats[label] = value

rates = document.get("valid_rates")
if not isinstance(rates, dict) or not rates:
    missing.append("valid_rates")
    valid_ops, valid_cases = 0, 0
else:
    valid_ops = len(rates)
    valid_cases = 0
    for entry in rates.values():
        for phase in (entry.values() if isinstance(entry, dict) else ()):
            if isinstance(phase, dict):
                for key in ("accepted", "unreachable", "conflicts", "rejected"):
                    count = phase.get(key)
                    if isinstance(count, int) and not isinstance(count, bool):
                        valid_cases += count

failures = document.get("failures")
if not isinstance(failures, list):
    missing.append("failures")
    failures_len = 0
else:
    failures_len = len(failures)

elapsed = document.get("running_time")
if isinstance(elapsed, bool) or not isinstance(elapsed, (int, float)) or elapsed <= 0:
    missing.append("running_time")

if missing:
    print("MISSING " + " ".join(missing))
else:
    fields = (stats["generated"], stats["operations_total"], stats["operations_selected"],
              stats["operations_tested"], valid_ops, valid_cases, stats["with_failures"],
              stats["unique_failures"], failures_len)
    print("STATS " + " ".join(str(field) for field in fields))
PYEOF
}

corroborate_completion() {
  # Three parameters: pass label, snapshot path, that pass's uvicorn access log. Writes
  # $SCRATCH/corroboration<name>.status (corroborated|uncorroborated) plus the detail line,
  # echoes the verdict, and returns 0 only when corroborated.
  local name="$1" report="$2" uviolog="$3" stats log_responses detail reason
  local generated ops_total ops_selected ops_tested valid_ops valid_cases with_failures unique_failures failures_len value
  stats="$(report_statistics "$report")"
  log_responses="$(grep -cE 'HTTP/1\.1" [0-9]{3}' "$uviolog" 2>/dev/null)"
  log_responses="${log_responses:-0}"
  case "$log_responses" in ''|*[!0-9]*) log_responses=0 ;; esac
  detail="independently collected uvicorn responses=$log_responses (floors: generated>=${CORROBORATION_MIN_REPORT_CASES}, log>=${CORROBORATION_MIN_LOG})"

  case "$stats" in
    MISSING*)
      record_uncorroborated "$name" "$detail" "report snapshot $report does not carry the statistic block a genuine run produces (absent or not a plain integer: ${stats#MISSING }) - there is nothing inside the report to cross-check against the independently collected uvicorn access log"
      return 1 ;;
    STATS*)
      set -- $stats
      if [ "$#" -ne 10 ]; then
        record_uncorroborated "$name" "$detail" "statistic extractor returned an incomplete record for $report ($# fields, expected 10) - corroboration cannot proceed"
        return 1
      fi
      generated="$2"; ops_total="$3"; ops_selected="$4"; ops_tested="$5"; valid_ops="$6"
      valid_cases="$7"; with_failures="$8"; unique_failures="$9"; failures_len="${10}"
      for value in "$generated" "$ops_total" "$ops_selected" "$ops_tested" "$valid_ops" \
                   "$valid_cases" "$with_failures" "$unique_failures" "$failures_len"; do
        case "$value" in ''|*[!0-9]*)
          record_uncorroborated "$name" "$detail" "statistic extractor returned a non-integer field ('$value') for $report - corroboration cannot proceed"
          return 1 ;;
        esac
      done
      detail="report statistics (generated=$generated ops tested/selected/total=$ops_tested/$ops_selected/$ops_total valid-rate ops/cases=$valid_ops/$valid_cases with/unique failures=$with_failures/$unique_failures failures listed=$failures_len) vs $detail (tolerance: log in [generated, generated*3+10])"
      ;;
    *)
      record_uncorroborated "$name" "$detail" "statistic extractor produced no verdict for $report - corroboration fails closed"
      return 1 ;;
  esac

  # reason now collects ONLY genuine internal-inconsistency clauses. The report-side absolute
  # floor is a different kind of refusal and is printed as such further down (RC-GATE-HONEST4,
  # critic finding 2): a shallow pass must never be quoted as a report that contradicts itself.
  reason=""
  if [ "$ops_tested" -lt 1 ] || [ "$ops_selected" -lt "$ops_tested" ] || [ "$ops_total" -lt "$ops_selected" ]; then
    reason="$reason operations(total>=selected>=tested>=1 violated at ${ops_total}/${ops_selected}/${ops_tested})"
  fi
  if [ "$valid_ops" -lt 1 ] || [ "$valid_ops" -gt "$ops_tested" ]; then
    reason="$reason valid-rate operations(${valid_ops} outside 1..${ops_tested})"
  fi
  if [ "$valid_cases" -lt "$valid_ops" ] || [ "$valid_cases" -gt "$generated" ]; then
    reason="$reason valid-rate cases(${valid_cases} outside ${valid_ops}..${generated})"
  fi
  if [ "$with_failures" -lt "$unique_failures" ] || [ "$failures_len" -lt "$unique_failures" ]; then
    reason="$reason failure counts(with_failures<unique_failures or ${failures_len} listed < ${unique_failures})"
  fi
  if [ -n "$reason" ]; then
    record_uncorroborated "$name" "$detail" "the report's own statistics are mutually inconsistent (${reason# }) - a report that contradicts itself, or one that carries a single number where a genuine run carries many, cannot corroborate anything"
    return 1
  fi
  # Absolute report-side floor, its own reason (RC-GATE-HONEST4, critic finding 2): a generated
  # total below CORROBORATION_MIN_REPORT_CASES is a FLOOR MISS - the pass was too shallow to
  # certify anything - and it is not a claim that the report contradicts itself. The verdict
  # (UNCORROBORATED), the recorded status file and the detail line are unchanged; only the
  # human-readable reason differs. Genuine self-contradiction is reported by the block above.
  if [ "$generated" -lt "$CORROBORATION_MIN_REPORT_CASES" ]; then
    record_uncorroborated "$name" "$detail" "report generated=${generated} is below the absolute floor CORROBORATION_MIN_REPORT_CASES=${CORROBORATION_MIN_REPORT_CASES} - this pass produced too few cases to corroborate anything; this is a floor miss, not a self-contradiction"
    return 1
  fi
  if [ "$log_responses" -lt "$CORROBORATION_MIN_LOG" ]; then
    record_uncorroborated "$name" "$detail" "this pass's access log holds ${log_responses} response(s), below the absolute floor of ${CORROBORATION_MIN_LOG} - a pass that served almost no traffic certifies nothing, whatever its report claims"
    return 1
  fi
  # Rule 4 - cross-source consistency, bound UNCHANGED: log responses must lie in
  # [generated, generated*3+10]. The band is deliberately ONE-SIDED on the low end
  # (RC-GATE-HONEST4, critic finding 3): when this pass's access log holds FEWER responses than
  # the report's generated cases - a genuine 37-case pass whose log shows 20 responses, say
  # because cases were filtered before the request or log lines were lost - the pass is refused.
  # That can refuse an honest pass; it can never admit a dishonest one, so the asymmetry is
  # accepted conservatism, not a bug: this bound only ever produces a FAIL, never a false PASS.
  # Loosening the lower side is NOT authorised in this unit - the lower bound is exactly what
  # stops a report from claiming more cases than the recorded traffic could support.
  if [ "$log_responses" -lt "$generated" ] || [ "$log_responses" -gt $(( generated * 3 + 10 )) ]; then
    record_uncorroborated "$name" "$detail" "the report's statistics do not agree with the independently collected uvicorn access log beyond the documented tolerance log in [generated, generated*3+10] (log=${log_responses} generated=${generated}) - the low side refuses on purpose: a log holding FEWER responses than the report's cases is refused rather than trusted, which can cost an honest pass a PASS but can never grant a dishonest one; loosening this bound is not authorised"
    return 1
  fi
  echo "corroboration: CORROBORATED - $detail - the report's statistics are mutually consistent and consistent with the access log this invocation collected; this says NOTHING about who wrote the report (see COMPLETION EVIDENCE in the header)"
  printf 'corroborated\n' > "$SCRATCH/corroboration$name.status"
  printf '%s\n' "$detail" > "$SCRATCH/corroboration-detail$name.txt"
}

record_uncorroborated() {
  # Three parameters: pass label, detail line, human reason. One job - record a refusal so the
  # classifier and the summary read the same state the echo printed.
  local name="$1" detail="$2" why="$3"
  echo "corroboration: UNCORROBORATED - $detail - $why"
  printf 'uncorroborated\n' > "$SCRATCH/corroboration$name.status"
  printf '%s\n' "$detail" > "$SCRATCH/corroboration-detail$name.txt"
}

classify_contract_pass() {
  local name="$1" rc="$2" elapsed="$3" live evidence msg sub report stop_reason running_time truncated evidence_kind plant
  local fresh clock_only report_mtime marker_mtime coverage log corroboration
  log="$SCRATCH/uvicorn-pass$name.log"
  live="$(cat "$SCRATCH/liveness-post$name.status" 2>/dev/null)"
  msg="$(cat "$SCRATCH/liveness-post$name.txt" 2>/dev/null)"
  evidence="$(grep -E "$BLOCKED_SIG" "$log" 2>/dev/null | head -8)"
  # Snapshot selection (RC-GATE-HONEST, critic finding 2; limits stated by RC-GATE-HONEST3).
  # reset_report_dir cleared $ST_REPORT/$sub at this pass's entry and planted .pass-start; a
  # candidate snapshot is evidence only if its mtime is strictly later than that marker, and no
  # other json may have been written after the snapshot. That refuses a stale report from an
  # earlier run and a report planted after the pass. It is a WINDOW filter, not provenance: mtime
  # on a same-user filesystem is not authority, so nothing in this function can show who wrote a
  # file that lands inside the window. What decides such a report is corroboration below, and
  # corroboration tests consistency only. Either way the wall clock may only REFUSE a pass, never
  # certify one.
  # The previous corroboration record is cleared first: corroborated|uncorroborated are written
  # only when a snapshot was actually compared with the access log, so a pass whose evidence was
  # refused (or truncated) before that comparison can never be summarised with a stale value.
  case "$name" in A) sub="strict" ;; *) sub="bookings" ;; esac
  printf 'not-assessed\n' > "$SCRATCH/corroboration$name.status"
  printf 'not assessed: no snapshot accepted for this pass yet\n' > "$SCRATCH/corroboration-detail$name.txt"
  report="$(ls -1t "$ST_REPORT/$sub"/.locked-*.json 2>/dev/null | head -1)"
  stop_reason=""; running_time=""; fresh=""
  if [ -n "$report" ]; then
    plant="$(find "$ST_REPORT/$sub" -maxdepth 1 -type f -name '*.json' ! -name '.locked-*' -newer "$report" 2>/dev/null | head -1)"
    if [ -n "$plant" ]; then
      fresh="no"
      echo "pass $name: evidence refused - $plant was written after this pass's snapshot ($report); a report planted after the pass cannot certify completion"
    else
      report_mtime="$(stat -c %Y "$report" 2>/dev/null)"
      marker_mtime="$(stat -c %Y "$ST_REPORT/$sub/.pass-start" 2>/dev/null)"
      if [ -n "$report_mtime" ] && [ -n "$marker_mtime" ] && [ "$report_mtime" -gt "$marker_mtime" ]; then
        fresh="yes"
      else
        fresh="no"
        echo "pass $name: evidence refused - snapshot $report (mtime ${report_mtime:-unknown}) is not strictly newer than this pass's .pass-start marker (${marker_mtime:-marker absent}): it was not written inside this pass's window, so it is not accepted as evidence for this pass (a freshness refusal, not a statement about who wrote it)"
      fi
    fi
  else
    fresh="no"
    echo "pass $name: evidence refused - no snapshot for this pass (snapshot_report did not run); a pass with no captured evidence certifies nothing"
  fi
  if [ "$fresh" = "yes" ]; then
    stop_reason="$(sed -n 's/.*"stop_reason":[[:space:]]*"\([a-z_]*\)".*/\1/p' "$report" | head -1)"
    running_time="$(sed -n 's/.*"running_time":[[:space:]]*\([0-9.]*\).*/\1/p' "$report" | head -1)"
  fi
  # Evidence outranks the clock (RC-BOUNDED, critic finding 1): the wall clock includes
  # 8-12s of schemathesis setup/report overhead outside --max-time, so it may not overrule
  # the pass's own report. completed/failure_limit => complete; max_time => truncated; only
  # when the report is missing or unparseable does the wall clock decide - and only to refuse.
  truncated=0
  evidence_kind=""
  clock_only=0
  case "$stop_reason" in
    completed|failure_limit) evidence_kind="report snapshot stop_reason=$stop_reason (what the report claims about its own run; corroborated against this invocation's access log, and corroboration never proves origin)" ;;
    max_time) truncated=1; evidence_kind="report snapshot stop_reason=max_time (the report states this run was cut off by --max-time)" ;;
    *) clock_only=1
       if [ -n "$report" ]; then
         evidence_kind="no accepted report for this pass (candidate refused) - wall-clock fallback (refusal only)"
       else
         evidence_kind="no parseable report - wall-clock fallback (refusal only)"
       fi
       if [ -n "$elapsed" ] && [ "$elapsed" -ge "$CONTRACT_BUDGET" ]; then truncated=1; fi ;;
  esac
  if [ "$rc" -eq 0 ] && [ "$truncated" -eq 1 ]; then
    # rc 0, but the pass consumed its whole --max-time budget: unfinished, proves nothing
    # about the contract - the script's own principle, applied to the contract phase.
    echo "pass $name: FAIL (incomplete: exit $rc after ${elapsed}s wall against the ${CONTRACT_BUDGET}s pass budget, schemathesis stop_reason=${stop_reason:-unknown} running_time=${running_time:-?}s from $report - an unfinished contract pass proves nothing about the contract; this is NOT a verdict that the contract was violated; raise --contract-budget or lower --max-examples and re-run)"
    printf 'fail\n' > "$SCRATCH/pass$name.status"
  elif [ "$rc" -eq 0 ] && [ "$live" = "up" ]; then
    if [ "$clock_only" -eq 1 ]; then
      echo "pass $name: completeness evidence: ${elapsed}s wall < ${CONTRACT_BUDGET}s budget (${evidence_kind}; stop_reason=${stop_reason:-unknown})"
    elif [ -n "$elapsed" ] && [ "$elapsed" -ge "$CONTRACT_BUDGET" ]; then
      echo "pass $name: completeness evidence: $evidence_kind, running_time=${running_time:-?}s inside the ${CONTRACT_BUDGET}s --max-time; wall clock ${elapsed}s exceeds the budget only by the schemathesis overhead outside --max-time (evidence outranks the clock)"
    else
      echo "pass $name: completeness evidence: $evidence_kind, running_time=${running_time:-?}s, wall ${elapsed}s < ${CONTRACT_BUDGET}s budget (from $report)"
    fi
    # RC-GATE-HONEST3: completion requires an accepted, internally consistent report whose
    # statistics are corroborated by this invocation's access log, AND the coverage floor met.
    # Corroboration is consistency only - it is not, and is never printed as, a provenance claim.
    if [ "$fresh" != "yes" ] || [ "$clock_only" -eq 1 ]; then
      echo "pass $name: FAIL (incomplete: no accepted, corroborated report for this pass (fresh=${fresh:-no}, stop_reason=${stop_reason:-unknown}); a pass with no usable completion evidence certifies nothing)"
      printf 'fail\n' > "$SCRATCH/pass$name.status"
    else
      corroborate_completion "$name" "$report" "$log"
      corroboration="$(cat "$SCRATCH/corroboration$name.status" 2>/dev/null)"
      if [ "$corroboration" != "corroborated" ]; then
        echo "pass $name: FAIL (incomplete: completion evidence not corroborated - $(cat "$SCRATCH/corroboration-detail$name.txt" 2>/dev/null); a report that contradicts itself, or whose statistics disagree with the independently collected uvicorn access log, cannot support a completion claim)"
        printf 'fail\n' > "$SCRATCH/pass$name.status"
      else
        coverage="$(cat "$SCRATCH/coverage$name.status" 2>/dev/null)"
        if [ "$coverage" != "met" ]; then
          echo "pass $name: FAIL (incomplete: coverage floor ${coverage:-UNRECORDED} - $(cat "$SCRATCH/coverage-detail$name.txt" 2>/dev/null); a pass that completed but never answered the status codes this app documents at this operation certifies nothing about the contract. This is NOT a verdict that the contract was violated: it is the missing-payload gap, and this gate stays red on pass B until the payload-seeding unit supplies valid POST /bookings data)"
          printf 'fail\n' > "$SCRATCH/pass$name.status"
        else
          echo "pass $name: exit $rc, post-pass liveness up, declared coverage floor met, report statistics corroborated by this invocation's access log (consistency only - the gate makes no claim about who wrote the report) -> ok"
          printf 'ok\n' > "$SCRATCH/pass$name.status"
        fi
      fi
    fi
  elif [ -n "$evidence" ] || [ "$live" = "down" ]; then
    echo "pass $name: BLOCKED (infrastructure - not a contract verdict; exit $rc)"
    if [ -n "$evidence" ]; then
      echo "  evidence from $log:"
      printf '%s\n' "$evidence"
    fi
    if [ "$live" = "down" ]; then
      echo "  evidence: post-pass pg_isready failed: $msg"
    fi
    printf 'blocked\n' > "$SCRATCH/pass$name.status"
  elif [ "$rc" -eq 124 ] || [ "$rc" -eq 143 ]; then
    # The wall-clock wrapper cut the pass off. An unfinished contract pass proves nothing
    # about the contract - same reasoning as the mutation phase's incomplete wording. The
    # line is deliberately distinct so no reader is told the contract was violated. Kept
    # non-passing: the verdict stays fail (gate exit 1), never ok, never silently blocked.
    echo "pass $name: FAIL (incomplete: exit $rc - the pass ran out of its ${CONTRACT_BUDGET}s --max-time budget or was signalled, and an unfinished contract pass proves nothing; this is NOT a verdict that the contract was violated; raise --contract-budget or lower --max-examples and re-run)"
    printf 'fail\n' > "$SCRATCH/pass$name.status"
  else
    echo "pass $name: FAIL (exit $rc, no infrastructure signature - genuine contract failure)"
    printf 'fail\n' > "$SCRATCH/pass$name.status"
  fi
}

# RC-BOUNDED (critic ruling): print what a bounded pass ACTUALLY covered - cases run
# (schemathesis' own summary line), the status codes genuinely served (counted from the pass
# server's uvicorn access log) and the schema-conformance outcome - so a reader can tell a
# bounded-but-complete pass from a truncated one. Nothing invented: anything unreadable
# prints unknown. (Schemathesis 4.x's JSON report is a per-operation summary carrying no
# per-response status codes, so the access log is the honest source for status coverage.)
print_pass_coverage() {
  # RC-BOUNDED (critic ruling) + RC-GATE-HONEST (critic findings 3 and 4): report what this
  # bounded pass ACTUALLY exercised, then evaluate its declared coverage floor and record the
  # outcome in $SCRATCH/coverage<name>.status (met|unmet) for the classifier. Raw case counts
  # are kept, but a distinct (method, path, status) tuple count is printed beside them so that
  # 37 cases of which 26 are 405 method probes cannot read as depth. "no failures recorded"
  # becomes a positive count of responses that actually went through the active check set:
  # absence of a failure string is not evidence, N validated responses is. Everything is read
  # from the two logs this pass produced; anything unreadable prints unknown and certifies
  # nothing. Three parameters, one job: measure, report, record.
  local name="$1" stlog="$2" uviolog="$3" cases codes tuples tuples_raw validated schema
  local floor_codes floor_tuples observed missing code out
  case "$name" in
    A) floor_codes="$FLOOR_A_CODES"; floor_tuples="$FLOOR_A_TUPLES" ;;
    *) floor_codes="$FLOOR_B_CODES"; floor_tuples="$FLOOR_B_TUPLES" ;;
  esac
  cases="$(grep -oE '[0-9]+ generated, [0-9]+ passed' "$stlog" 2>/dev/null | tail -1)"
  codes="$(grep -oE 'HTTP/1\.1" [0-9]{3}' "$uviolog" 2>/dev/null | awk '{print $NF}' | sort | uniq -c | awk '{printf "%s x%s ", $2, $1}')"
  observed="$(grep -oE 'HTTP/1\.1" [0-9]{3}' "$uviolog" 2>/dev/null | awk '{print $NF}' | sort -u | tr '\n' ' ')"
  validated="$(grep -cE 'HTTP/1\.1" [0-9]{3}' "$uviolog" 2>/dev/null)"
  tuples_raw="$(grep -oE '"[A-Z]+ [^"]* HTTP/1\.1" [0-9]{3}' "$uviolog" 2>/dev/null | sort -u)"
  tuples="$(printf '%s' "$tuples_raw" | grep -c .)"
  if [ -z "$codes" ]; then codes="unknown (no access-log lines readable in $uviolog)"; fi
  if grep -qiE 'Failed Checks|failed validation' "$stlog" 2>/dev/null; then
    schema="contract check failures RECORDED (see $stlog)"
  else
    schema="contract check failures recorded: 0"
  fi
  missing=""
  for code in $floor_codes; do
    case " $observed " in
      *" $code "*) ;;
      *) missing="$missing $code" ;;
    esac
  done
  if [ "${tuples:-0}" -lt "$floor_tuples" ]; then
    missing="$missing tuples(${tuples:-0}<${floor_tuples})"
  fi
  case "$name" in A) _min="$FLOOR_A_MIN" ;; *) _min="$FLOOR_B_MIN" ;; esac
  counts_tbl="$(grep -oE 'HTTP/1\.1" [0-9]{3}' "$uviolog" 2>/dev/null | awk '{print $NF}' | sort | uniq -c | awk '{print $2, $1}')"
  for pair in $_min; do
    c="${pair%%=*}"; n="${pair##*=}"
    got="$(awk -v c="$c" '$1==c{print $2}' <<<"$counts_tbl" | head -1)"
    got="${got:-0}"
    if [ "$got" -lt "$n" ]; then missing="$missing ${c}(${got}<${n})"; fi
  done
  if [ "$name" = "A" ]; then
    non405="$(grep -oE 'HTTP/1\.1" [0-9]{3}' "$uviolog" 2>/dev/null | awk '{print $NF}' | grep -v '^405$' | wc -l)"
    non405="${non405:-0}"
    if [ "$non405" -lt "$FLOOR_A_NON405" ]; then missing="$missing non405(${non405}<${FLOOR_A_NON405})"; fi
    total405="$(grep -oE 'HTTP/1\.1" 405' "$uviolog" 2>/dev/null | wc -l)"
    total405="${total405:-0}"
    if [ "${validated:-0}" -gt 0 ]; then
      share=$(( total405 * 100 / validated ))
      if [ "$share" -gt "$FLOOR_A_405_SHARE_MAX" ]; then missing="$missing 405share(${share}%>${FLOOR_A_405_SHARE_MAX}%)"; fi
    fi
  fi
  if [ -z "$observed" ]; then
    out="UNRECORDED: this pass's access log yielded no response lines, so no coverage can be certified (looked in $uviolog)"
    printf 'unmet\n' > "$SCRATCH/coverage$name.status"
  elif [ -n "$missing" ]; then
    out="UNMET: absent documented code(s):${missing}; floor for pass $name is codes [$floor_codes] plus at least $floor_tuples distinct (method, path, status) tuples"
    printf 'unmet\n' > "$SCRATCH/coverage$name.status"
  else
    out="MET: all of [$floor_codes] observed and ${tuples} distinct tuples >= $floor_tuples"
    printf 'met\n' > "$SCRATCH/coverage$name.status"
  fi
  echo "pass $name coverage: raw cases ${cases:-unknown}; distinct (method, path, status) combinations actually exercised: ${tuples:-unknown}; status codes observed in this pass's uvicorn access log: $codes; responses served and run through the active check set (status_code + content_type + response_schema conformance): ${validated:-unknown}; $schema"
  echo "pass $name coverage floor: $out"
  printf '%s\n' "$out" > "$SCRATCH/coverage-detail$name.txt"
}

# The one database name this invocation owns: <test-db base>_rc_<pid>. Pure - it returns
# the name on stdout and touches nothing.
contract_db_name() {
  printf '%s\n' "${1%_test}_rc_$$"
}

# Reap orphaned per-invocation databases (gate 11/12, RC-FIX). The EXIT/INT/TERM trap
# cannot fire on SIGKILL and exit 137 is a routine outcome on this device, so
# <base>_rc_<pid> databases accumulate unless something sweeps them at start of phase.
# A name is dropped only when its embedded PID has no /proc entry: a live PID - including
# this run's own - is always preserved. Inventory and count are printed, never silent.
sweep_orphan_dbs() {
  local base="$1" names name pid removed=0 kept=0
  case "$PG_HOST" in
    127.0.0.1|localhost|::1) ;;
    *) echo "orphan sweep: skipped ($PG_HOST is not the loopback scratch cluster)"; return 0 ;;
  esac
  if [ "$PG_PORT" != "5433" ] || ! command -v runuser >/dev/null 2>&1; then
    echo "orphan sweep: skipped (no cluster-admin path to $PG_HOST:$PG_PORT)"
    return 0
  fi
  names="$(runuser -u pgtest -- psql -h "$PG_HOST" -p "$PG_PORT" -d postgres -tAc \
    "SELECT datname FROM pg_database WHERE datname LIKE '${base}_rc_%' ORDER BY datname" 2>"$SCRATCH/sweep.err")"
  if [ $? -ne 0 ]; then
    echo "orphan sweep: could not list ${base}_rc_* on $PG_HOST:$PG_PORT:"
    cat "$SCRATCH/sweep.err"
    return 1
  fi
  for name in $names; do
    pid="${name##*_rc_}"
    case "$pid" in
      ''|*[!0-9]*) echo "orphan sweep: keeping $name (no PID in the name to check)"; kept=$((kept+1)); continue ;;
    esac
    if [ "$pid" = "$$" ] || [ -d "/proc/$pid" ]; then
      echo "orphan sweep: keeping $name (pid $pid is alive)"
      kept=$((kept+1))
    elif runuser -u pgtest -- dropdb -h "$PG_HOST" -p "$PG_PORT" "$name" 2>>"$SCRATCH/sweep.err"; then
      echo "orphan sweep: dropped $name (pid $pid is not alive)"
      removed=$((removed+1))
    else
      echo "orphan sweep: could not drop $name (pid $pid is not alive)"
    fi
  done
  echo "orphan sweep: $removed removed, $kept preserved among ${base}_rc_* on $PG_HOST:$PG_PORT"
  return 0
}

# Per-invocation scratch database on the loopback scratch cluster, through the
# cluster-admin path (the same runuser -u pgtest path pg-local.sh's ensure_db uses).
# The clinic role has no CREATEDB privilege, so the admin path is the only correct one.
# The name is a parameter (from contract_db_name), not a side effect of this function.
provision_contract_db() {
  local name="$1"
  case "$PG_HOST" in
    127.0.0.1|localhost|::1) ;;
    *) echo "  isolation: cannot administer $PG_HOST - the contract phase only supports the loopback scratch cluster"; return 1 ;;
  esac
  if [ "$PG_PORT" != "5433" ] || ! command -v runuser >/dev/null 2>&1; then
    echo "  isolation: cannot administer the cluster at $PG_HOST:$PG_PORT through the scratch cluster-admin path"
    return 1
  fi
  if runuser -u pgtest -- createdb -h "$PG_HOST" -p "$PG_PORT" -O "$PG_USER" "$name" 2>"$SCRATCH/createdb.err"; then
    RC_DB_CREATED=1
    echo "  isolation: created per-invocation contract database $name (this PID only; a shared scratch database is never used)"
    runuser -u pgtest -- psql -h "$PG_HOST" -p "$PG_PORT" -d postgres -tAc \
      "SELECT '  cluster listing confirms: ' || datname FROM pg_database WHERE datname = '$name'"
    return 0
  fi
  echo "  isolation: createdb $name failed:"
  cat "$SCRATCH/createdb.err"
  return 1
}

# Seed through the app's own POST /reset (no SQL in the harness): two future slots,
# so pass B has a meaningful POST /bookings target on a database that starts empty.
seed_contract_db() {
  local start end payload http_code url
  start="$(date -u -d '+1 day' +'%Y-%m-%dT%H:%M:%SZ')"
  end="$(date -u -d '+2 days' +'%Y-%m-%dT%H:%M:%SZ')"
  payload="{\"slots\":[{\"id\":\"rc-s1\",\"provider\":\"Dr Alaba\",\"start\":\"$start\",\"end\":\"$end\"},{\"id\":\"rc-s2\",\"provider\":\"Dr Bello\",\"start\":\"$start\",\"end\":\"$end\"}]}"
  url="http://127.0.0.1:$PORT/reset"
  http_code="$(curl -sS -o "$SCRATCH/seed-body.json" -w '%{http_code}' -X POST \
    "$url" -H "X-API-Key: $API_KEY" \
    -H 'Content-Type: application/json' -d "$payload" 2>"$SCRATCH/seed-curl.err")"
  case "$http_code" in
    200|201|202|204)
      printf 'seeded\n' > "$SCRATCH/seed.status"
      echo "  seed: POST /reset planted 2 future slots in $RC_DB"
      return 0 ;;
    ''|000)
      printf 'transport\n' > "$SCRATCH/seed.status"
      echo "  seed: POST /reset produced no HTTP response from $url (connection failed)"
      echo "  evidence: $(head -3 "$SCRATCH/seed-curl.err" 2>/dev/null)"
      return 1 ;;
    *)
      printf 'http\n' > "$SCRATCH/seed.status"
      echo "  seed: POST /reset answered HTTP $http_code - the server replied, so this is an application failure, not infrastructure"
      echo "  evidence: HTTP $http_code response body:"
      head -c 1200 "$SCRATCH/seed-body.json" 2>/dev/null
      echo ""
      return 2 ;;
  esac
}

# Map the recorded seeding outcome onto a pass verdict (WARN 2, gate 8): the application
# answered an HTTP status -> FAIL (a real defect, so no re-run loop); no answer at all ->
# BLOCKED infrastructure. One parameter: the classification is read from the seed record,
# never from an exit code the caller cannot see past a negated condition.
classify_seed() {
  case "$(cat "$SCRATCH/seed.status" 2>/dev/null)" in
    http)
      echo "pass $1: FAIL (POST /reset answered an HTTP status - application defect, not infrastructure; not a re-run case)"
      printf 'fail\n' > "$SCRATCH/pass$1.status" ;;
    *)
      echo "pass $1: BLOCKED (POST /reset gave no HTTP response - infrastructure)"
      printf 'blocked\n' > "$SCRATCH/pass$1.status" ;;
  esac
}

# Scratch Postgres: probe first, and only start the workspace cluster if it is
# down (started as a child of this script and stopped by the trap, because
# knowledge/local-postgres.md says on demand, never kept running).
ensure_pg() {
  pg_isready -h 127.0.0.1 -p 5433 -U clinic -d clinic_test -t 5 >/dev/null 2>&1 && return 0
  echo "scratch Postgres down - starting it for the duration of this pass"
  bash /workspace/multiagent/tools/pg-local.sh run > "$PG_LOCAL_LOG" 2>&1 &
  PG_LOCAL_PID=$!
  for _ in $(seq 1 60); do
    pg_isready -h 127.0.0.1 -p 5433 -U clinic -d clinic_test -t 2 >/dev/null 2>&1 && return 0
    kill -0 "$PG_LOCAL_PID" 2>/dev/null || break
    sleep 1
  done
  echo "scratch Postgres did not come up - see $PG_LOCAL_LOG"
  return 1
}

echo "== release-check: repo $REPO | phases $PHASES =="
if want fast || want contract; then
  ensure_pg || echo "warning: proceeding without Postgres; DB-backed phases will report BLOCKED"
fi

# -------------------------------------------------------------------------------------
# Phase 1: the fast gate, unchanged. A release pass is a superset of "done".
# -------------------------------------------------------------------------------------
if want fast; then
  echo
  echo "--- phase 1/3 fast gate: bash scripts/check.sh (frozen artifact, project venv pinned on PATH) ---"
  if [ ! -x "$PYVENV/bin/python" ]; then
    echo "phase 1 fast gate: BLOCKED (project venv missing at $PYVENV - run: uv sync; the gate refuses an ambient fallback, because on this device an ambient PATH resolves a pytest without asyncpg)"
    R_FAST="BLOCKED (project venv missing at $PYVENV) - re-run after uv sync"
    OVERALL=1
  else
    # scripts/check.sh stays byte-identical (blob 6ee532ba); only this wrapper defines the
    # interpreter environment, so PATH cannot pick up the stray /root/.local/bin/pytest.
    PATH="$PYVENV/bin:$PATH" bash scripts/check.sh
    rc=$?
    R_FAST="exit $rc"
    [ $rc -eq 0 ] || OVERALL=1
  fi
  echo "phase 1 fast gate: $R_FAST"
fi

# -------------------------------------------------------------------------------------
# Phase 2: Schemathesis contract fuzzing against the real app over a real socket.
# -------------------------------------------------------------------------------------
if want contract; then
  echo
  echo "--- phase 2/3 contract fuzzing (Schemathesis) ---"

  # Gate 11: clear this phase's own verdict/liveness/seed records at entry, so a record left
  # by a previous run can never be read as this run's verdict. Only these records are
  # removed - the directory and unrelated artifacts (logs, reports) survive.
  mkdir -p "$SCRATCH"
  rm -f "$SCRATCH"/passA.status "$SCRATCH"/passB.status "$SCRATCH"/liveness-*.status "$SCRATCH"/seed.status "$SCRATCH"/coverageA.status "$SCRATCH"/coverageB.status "$SCRATCH"/coverage-detailA.txt "$SCRATCH"/coverage-detailB.txt "$SCRATCH"/corroborationA.status "$SCRATCH"/corroborationB.status "$SCRATCH"/corroboration-detailA.txt "$SCRATCH"/corroboration-detailB.txt
  echo "state: cleared this phase's verdict/liveness/seed/coverage records in $SCRATCH (previous runs' records are never read as this run's verdicts)"

  DSN_FIELDS="$(uv run --no-sync python tests/dsn_env.py)"
  IFS=$'\x1f' read -r DSN_STATE PG_HOST PG_PORT PG_DB PG_USER PG_SOCK DSN_NOTE <<< "$DSN_FIELDS"
  if [ "$DSN_STATE" = "refused" ]; then
    R_CONTRACT="BLOCKED (test DSN refused: $DSN_NOTE) - re-run required"
    CONTRACT_BLOCKED=1
  else
    RC_DB="$(contract_db_name "$PG_DB")"
    if [ -n "$DSN_NOTE" ]; then echo "dsn note: $DSN_NOTE"; fi
    pg_isready -h "$PG_HOST" -p "$PG_PORT" -U "$PG_USER" -d "$PG_DB" -t 10
    if [ $? -ne 0 ]; then
      R_CONTRACT="BLOCKED (Postgres $PG_HOST:$PG_PORT unreachable - start it as a persistent background task: bash /workspace/multiagent/tools/pg-local.sh run) - re-run required"
      CONTRACT_BLOCKED=1
    elif [ ! -x "$ST_BIN" ]; then
      R_CONTRACT="BLOCKED (schemathesis not installed in $PYVENV) - re-run required"
      CONTRACT_BLOCKED=1
    elif ! sweep_orphan_dbs "${PG_DB%_test}"; then
      R_CONTRACT="BLOCKED (could not sweep orphaned per-invocation databases on the scratch cluster) - re-run required"
      CONTRACT_BLOCKED=1
    elif ! provision_contract_db "$RC_DB"; then
      R_CONTRACT="BLOCKED (could not provision the per-invocation contract database; the contract phase never falls back to a shared scratch database) - re-run required"
      CONTRACT_BLOCKED=1
    else
      mkdir -p "$SCRATCH" "$ST_REPORT"

      # Scratch DSN for the server process, and a scratch key the script chose. Nothing
      # here reads .env: the app falls back to env only. The server is aimed at the
      # per-invocation database provisioned above - never a shared scratch database.
      DSN="postgres://${PG_USER}@${PG_HOST}:${PG_PORT}/${RC_DB}"
      export API_KEY="u4-release-scratch-key"
      export DATABASE_URL="$DSN"

      # pick a free scratch port
      PORT="$(uv run --no-sync python - "$PORT" <<'PY'
import socket, sys
start = int(sys.argv[1])
for p in (start, start + 1, start + 2, 8199, 7777, 9911):
    with socket.socket() as s:
        s.settimeout(1)
        try:
            s.bind(("127.0.0.1", p))
        except OSError:
            continue
        print(p)
        break
PY
)"
      echo "server: uvicorn 127.0.0.1:$PORT | db $PG_HOST:$PG_PORT/$RC_DB (per-invocation) | auth X-API-Key (scratch value)"

      # ---- pass A: its own server, its own log, pg_isready before and after ----
      echo "pass A liveness:"
      probe_liveness preA
      LIVENESS_PRE_A="$(cat "$SCRATCH/liveness-preA.status")"
      if [ "$LIVENESS_PRE_A" = "down" ]; then
        record_blocked A "pre-pass pg_isready failed (infrastructure)"
      elif ! start_server "$SCRATCH/uvicorn-passA.log"; then
        record_blocked A "uvicorn did not serve /openapi.json - see $SCRATCH/uvicorn-passA.log"
        tail -20 "$SCRATCH/uvicorn-passA.log"
      elif ! seed_contract_db; then
        classify_seed A
      else
        # FastAPI derives operationIds from the handler name and the path
        # (create_booking_bookings_post, reset_reset_post). They are read from the
        # live document instead of being hard-coded, so a renamed handler cannot
        # silently turn the exclusions into no-ops.
        OPIDS="$(uv run --no-sync python - "http://127.0.0.1:$PORT/openapi.json" <<'PY'
import json
import sys
import urllib.request

with urllib.request.urlopen(sys.argv[1], timeout=10) as response:
    doc = json.loads(response.read().decode())
found = {}
for path, ops in doc.get("paths", {}).items():
    for method, op in ops.items():
        if method in {"get", "post", "put", "delete", "patch"}:
            found[f"{method.upper()} {path}"] = op.get("operationId")
print(found.get("POST /bookings", ""))
print(found.get("POST /reset", ""))
PY
)"
        OPID_BOOKINGS="$(printf '%s\n' "$OPIDS" | sed -n 1p)"
        OPID_RESET="$(printf '%s\n' "$OPIDS" | sed -n 2p)"
        if [ -z "$OPID_BOOKINGS" ] || [ -z "$OPID_RESET" ]; then
          echo "filter discovery failed for POST /bookings or POST /reset"
        fi
        echo "operations: POST /bookings = $OPID_BOOKINGS, POST /reset = $OPID_RESET"

        ST_COMMON=(run "http://127.0.0.1:$PORT/openapi.json"
          --header "X-API-Key: $API_KEY"
          --workers 1
          --request-timeout 10
          --rate-limit auto
          --max-time "$CONTRACT_BUDGET"
          --phases "$CONTRACT_PHASES"
          --generation-database none
          --suppress-health-check data_too_large,filter_too_much,too_slow,large_base_example
          --no-color)
        if [ $USE_BASELINE -eq 1 ] && [ -f "$BASELINE" ]; then
          ST_COMMON+=(--baseline "$BASELINE")
          echo "baseline: comparing against $BASELINE"
        fi
        if [ $ACCEPT_BASELINE -eq 1 ]; then
          ST_COMMON+=(--baseline-update)
          echo "baseline: this run's failures will be recorded as accepted in $BASELINE"
        fi

        ST_EXCLUDE_A=(--exclude-path /reset)
        [ -n "$OPID_RESET" ] && ST_EXCLUDE_A+=(--exclude-operation-id "$OPID_RESET")
        [ -n "$OPID_BOOKINGS" ] && ST_EXCLUDE_A+=(--exclude-operation-id "$OPID_BOOKINGS")

        echo "pass A (strict, all operations except POST /reset and POST /bookings):"
        reset_report_dir strict   # gate 11 (RC-GATE-HONEST): this pass's report tree starts empty; the .pass-start marker planted here is a freshness window filter, not provenance
        T_A0=$(date +%s)   # per-pass wall clock (RC-COMPLETE): measured for THIS pass only,
        timeout $(( CONTRACT_BUDGET + 30 )) "$ST_BIN" "${ST_COMMON[@]}" \
          --max-examples "$MAX_EXAMPLES_A" --max-failures 10 \
          --checks not_a_server_error,status_code_conformance,content_type_conformance,response_schema_conformance \
          "${ST_EXCLUDE_A[@]}" \
          --report-dir "$ST_REPORT/strict" --report json 2>&1 | tee "$SCRATCH/schemathesis-passA.log"
        RC_A=$?   # pipefail: while tee succeeds this stays schemathesis' own exit status
        snapshot_report strict   # RC-GATE-HONEST2
        ELAPSED_A=$(( $(date +%s) - T_A0 ))   # never a phase-level timer
        probe_liveness postA
        LIVENESS_POST_A="$(cat "$SCRATCH/liveness-postA.status")"
        # coverage first (RC-GATE-HONEST): the classifier needs this pass's coverage record
        print_pass_coverage A "$SCRATCH/schemathesis-passA.log" "$SCRATCH/uvicorn-passA.log"
        classify_contract_pass A "$RC_A" "$ELAPSED_A"
      fi
      stop_server

      # ---- pass B: a second server, a second log, pg_isready before and after ----
      echo "pass B liveness:"
      probe_liveness preB
      LIVENESS_PRE_B="$(cat "$SCRATCH/liveness-preB.status")"
      if [ -z "$OPID_BOOKINGS" ]; then
        record_blocked B "could not resolve the POST /bookings operationId, so pass B cannot be scoped to one operation (pass A never reached the OpenAPI document)"
      elif [ "$LIVENESS_PRE_B" = "down" ]; then
        record_blocked B "pre-pass pg_isready failed (infrastructure)"
      elif ! start_server "$SCRATCH/uvicorn-passB.log"; then
        record_blocked B "uvicorn did not serve /openapi.json - see $SCRATCH/uvicorn-passB.log"
        tail -20 "$SCRATCH/uvicorn-passB.log"
      elif ! seed_contract_db; then
        classify_seed B
      else
        echo "pass B (POST /bookings only, full check set: 429 is documented, so status_code_conformance applies):"
        reset_report_dir bookings   # gate 11 (RC-GATE-HONEST): this pass's report tree starts empty; the .pass-start marker planted here is a freshness window filter, not provenance
        T_B0=$(date +%s)   # per-pass wall clock (RC-COMPLETE) for THIS pass only
        timeout $(( CONTRACT_BUDGET + 30 )) "$ST_BIN" "${ST_COMMON[@]}" \
          --max-examples "$MAX_EXAMPLES_B" --max-failures 5 \
          --checks not_a_server_error,status_code_conformance,response_schema_conformance \
          --include-operation-id "$OPID_BOOKINGS" \
          --report-dir "$ST_REPORT/bookings" --report json 2>&1 | tee "$SCRATCH/schemathesis-passB.log"
        RC_B=$?   # pipefail: while tee succeeds this stays schemathesis' own exit status
        snapshot_report bookings   # RC-GATE-HONEST2
        ELAPSED_B=$(( $(date +%s) - T_B0 ))   # never a phase-level timer
        probe_liveness postB
        LIVENESS_POST_B="$(cat "$SCRATCH/liveness-postB.status")"
        # coverage first (RC-GATE-HONEST): the classifier needs this pass's coverage record
        print_pass_coverage B "$SCRATCH/schemathesis-passB.log" "$SCRATCH/uvicorn-passB.log"
        classify_contract_pass B "$RC_B" "$ELAPSED_B"
      fi

      # Aggregation reads the verdict files, which are now the only place a pass verdict
      # lives. A BLOCKED is never a pass and never a FAIL verdict either - it carries its
      # own exit semantics (3) and a re-run instruction.
      PASS_STATUS_A="$(read_verdict A)"
      PASS_STATUS_B="$(read_verdict B)"
      if [ "$PASS_STATUS_A" = "blocked" ] || [ "$PASS_STATUS_B" = "blocked" ]; then CONTRACT_BLOCKED=1; fi
      if [ "$PASS_STATUS_A" = "fail" ] || [ "$PASS_STATUS_B" = "fail" ]; then OVERALL=1; fi
      R_CONTRACT="pass A exit ${RC_A:--} ($PASS_STATUS_A), pass B exit ${RC_B:--} ($PASS_STATUS_B) (POST /reset excluded: destroys state; POST /bookings: full conformance, 429 documented); liveness preA=${LIVENESS_PRE_A:--} postA=${LIVENESS_POST_A:--} preB=${LIVENESS_PRE_B:--} postB=${LIVENESS_POST_B:--}; completeness A=${ELAPSED_A:--}s B=${ELAPSED_B:--}s vs budget ${CONTRACT_BUDGET}s (evidence first: the snapshot's stop_reason and statistics, corroborated against this invocation's access log; wall clock is a refusal-only fallback when no parseable report exists; the gate claims consistency, never origin); database $RC_DB (per-invocation, dropped at cleanup); logs $SCRATCH/uvicorn-passA.log and $SCRATCH/uvicorn-passB.log; declared coverage floors (see the top of this script): pass A [${FLOOR_A_CODES}] tuples>=${FLOOR_A_TUPLES} -> $(cat "$SCRATCH/coverageA.status" 2>/dev/null || echo UNRECORDED); corroboration A=$(cat $SCRATCH/corroborationA.status 2>/dev/null || echo UNRECORDED), B=$(cat $SCRATCH/corroborationB.status 2>/dev/null || echo UNRECORDED); pass B [${FLOOR_B_CODES}] tuples>=${FLOOR_B_TUPLES} -> $(cat "$SCRATCH/coverageB.status" 2>/dev/null || echo UNRECORDED)"
      if [ "$CONTRACT_BLOCKED" -eq 1 ]; then
        R_CONTRACT="BLOCKED - infrastructure failure during the contract phase (evidence printed above); re-run required, a BLOCKED is not a pass: $R_CONTRACT"
      fi
      # RC-BOUNDED (critic finding 2): retain the evidence. This run's schemathesis report
      # JSONs and tee'd summaries are archived under .release-work/archive/<UTC>/, which
      # .gitignore already ignores - so a future survey of stop_reason values is verifiable
      # instead of cleared, and generated reports are never committed.
      ARCHIVE="$SCRATCH/archive/$(date -u +%Y%m%dT%H%M%SZ)"
      if mkdir -p "$ARCHIVE" 2>/dev/null; then
        cp "$ST_REPORT"/strict/*.json "$ST_REPORT"/strict/.locked-*.json "$ST_REPORT"/bookings/*.json "$ST_REPORT"/bookings/.locked-*.json "$SCRATCH"/schemathesis-passA.log "$SCRATCH"/schemathesis-passB.log "$SCRATCH"/uvicorn-passA.log "$SCRATCH"/uvicorn-passB.log "$SCRATCH"/coverageA.status "$SCRATCH"/coverageB.status "$SCRATCH"/coverage-detailA.txt "$SCRATCH"/coverage-detailB.txt "$SCRATCH"/corroborationA.status "$SCRATCH"/corroborationB.status "$SCRATCH"/corroboration-detailA.txt "$SCRATCH"/corroboration-detailB.txt "$ARCHIVE"/ 2>/dev/null
        echo "evidence archive: $ARCHIVE (gitignored, retained by design; report JSONs, access logs and coverage records are never committed)"
        if git check-ignore -q "$SCRATCH" 2>/dev/null; then echo "archive hygiene: git check-ignore confirms $SCRATCH is ignored - nothing generated is committed"; else echo "archive hygiene: WARNING - $SCRATCH is NOT gitignored"; fi
      fi
      cleanup
      SERVER_PID=""
    fi
  fi
  echo "phase 2 contract: $R_CONTRACT"
fi

# -------------------------------------------------------------------------------------
# Phase 3: sample-based mutation testing (mutmut), scratch tree only.
# -------------------------------------------------------------------------------------
if want mutation; then
  echo
  echo "--- phase 3/3 mutation testing (mutmut, sampled) ---"
  if [ ! -x "$MUT_BIN" ]; then
    R_MUTATION="BLOCKED (mutmut not installed in $PYVENV)"
    OVERALL=1
  elif [ ! -f "$SEM_SHIM" ]; then
    R_MUTATION="BLOCKED (device shim $SEM_SHIM missing: this container has no /dev/shm, so CPython multiprocessing - and mutmut - cannot run)"
    OVERALL=1
  else
    rm -rf "$MUTDIR"
    mkdir -p "$MUTDIR/sample" "$MUTDIR/tests"

    # Verbatim extract of the sampled functions - same text the app runs.
    uv run --no-sync python - "$MUTDIR" <<'PY'
import ast
import pathlib
import sys

target = pathlib.Path(sys.argv[1])
SOURCES = [
    {
        "source": "api/server.py",
        "module": "booking_pure",
        "names": [
            "iso",
            "row_to_booking",
            "row_to_slot",
            "sha256",
            "constant_time_eq",
            "ApiError",
            "clean_str",
            "encode_cursor",
            "decode_cursor",
        ],
        "constants": [],
        "imports": "import base64\nimport hashlib\nimport hmac\nimport json\nfrom datetime import UTC, datetime\nfrom typing import Any\n\nimport asyncpg\n",
    },
    {
        "source": "api/textguard.py",
        "module": "textguard_pure",
        "names": ["control_char_in"],
        "constants": ["CONTROL_CHARS_RE"],
        "imports": "import re\n",
    },
]


def extract(spec: dict) -> list[str]:
    """Verbatim source segments of exactly the definitions this spec asks for."""
    src = pathlib.Path(spec["source"]).read_text()
    chunks, found = [], set()
    for node in ast.parse(src).body:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            if node.name in spec["names"]:
                found.add(node.name)
                chunks.append(ast.get_source_segment(src, node))
        elif (
            isinstance(node, ast.Assign)
            and node.targets
            and isinstance(node.targets[0], ast.Name)
            and node.targets[0].id in spec["constants"]
        ):
            found.add(node.targets[0].id)
            chunks.append(ast.get_source_segment(src, node))
    missing = sorted((set(spec["names"]) | set(spec["constants"])) - found)
    if missing:
        raise SystemExit(f"sample extraction failed, not found in {spec['source']}: {missing}")
    return chunks


for spec in SOURCES:
    chunks = extract(spec)
    header = (
        '"""VERBATIM EXTRACT - generated by scripts/release-check.sh, do not edit.\n\n'
        "Source: {source}, pulled with ast.get_source_segment so the mutated text is\n"
        "byte-identical to the shipped code for these definitions.\"\"\"\n".format(
            source=spec["source"]
        )
        + spec["imports"]
        + "\n\n\n"
    )
    (target / "sample" / (spec["module"] + ".py")).write_text(header + "\n\n\n".join(chunks) + "\n")
    print("sample: %d defs extracted from %s -> sample.%s" % (len(chunks), spec["source"], spec["module"]))
(target / "sample" / "__init__.py").write_text("")
PY
    cp scripts/release-samples/tests_booking_pure.py "$MUTDIR/tests/test_booking_pure.py"
    cp scripts/release-samples/mutmut-scratch-pyproject.toml "$MUTDIR/pyproject.toml"
    cp scripts/release-samples/sitecustomize.py "$MUTDIR/sitecustomize.py"

    echo "sample: api/server.py pure functions + ApiError, api/textguard.py control_char_in (U5-FIX 5); harness scripts/release-samples/tests_booking_pure.py"
    T_MUT=$(date +%s)
    ( cd "$MUTDIR" && LD_PRELOAD="$SEM_SHIM" PYTHONPATH="$MUTDIR" timeout "$MUTATION_BUDGET" "$MUT_BIN" run --max-children "$MUT_CHILDREN" ) \
      > "$MUTDIR/mutmut-run.log" 2>&1
    RC_MUT=$?
    ( cd "$MUTDIR" && LD_PRELOAD="$SEM_SHIM" PYTHONPATH="$MUTDIR" "$MUT_BIN" results ) > "$MUTDIR/mutmut-results.txt" 2>&1

    # mutmut writes progress with carriage returns, so flatten them before parsing.
    # Counters come from mutmut's own summary line, e.g.
    #   121/121  🎉 113 🫥 0 ⏰ 0 🤔 0  🙁 8 🔇 0 🧙 0
    SUMMARY_LINE="$(tr '\r' '\n' < "$MUTDIR/mutmut-run.log" | grep -oE '[0-9]+/[0-9]+ +.*' | tail -1)"
    DONE="$(printf '%s' "$SUMMARY_LINE" | sed -n 's#^\([0-9][0-9]*\)/\([0-9][0-9]*\).*#\1#p')"
    TOTAL_MUT="$(printf '%s' "$SUMMARY_LINE" | sed -n 's#^\([0-9][0-9]*\)/\([0-9][0-9]*\).*#\2#p')"
    KILLED="$(printf '%s' "$SUMMARY_LINE" | grep -oP '🎉 \K[0-9]+' || true)"
    NOT_COVERED="$(printf '%s' "$SUMMARY_LINE" | grep -oP '🫥 \K[0-9]+' || true)"
    TIMEOUTS="$(printf '%s' "$SUMMARY_LINE" | grep -oP '⏰ \K[0-9]+' || true)"
    SUSPICIOUS="$(printf '%s' "$SUMMARY_LINE" | grep -oP '🤔 \K[0-9]+' || true)"
    SURVIVED="$(printf '%s' "$SUMMARY_LINE" | grep -oP '🙁 \K[0-9]+' || true)"
    MUT_SECONDS=$(( $(date +%s) - T_MUT ))
    KILLED=${KILLED:-0}; SURVIVED=${SURVIVED:-0}; TIMEOUTS=${TIMEOUTS:-0}
    SUSPICIOUS=${SUSPICIOUS:-0}; NOT_COVERED=${NOT_COVERED:-0}
    CHECKED=$(( KILLED + SURVIVED + TIMEOUTS + SUSPICIOUS ))
    if [ "$CHECKED" -gt 0 ]; then
      SCORE=$(( (100 * KILLED) / CHECKED ))
    else
      SCORE=0
    fi
    grep ': survived' "$MUTDIR/mutmut-results.txt" | sed 's/^ *//' > "$MUTDIR/survived.txt" 2>/dev/null

    if [ -z "$TOTAL_MUT" ] || [ "$TOTAL_MUT" = "0" ]; then
      R_MUTATION="BLOCKED (no mutants ran - see $MUTDIR/mutmut-run.log; mutmut exit $RC_MUT)"
      tail -12 "$MUTDIR/mutmut-run.log"
      OVERALL=1
    elif [ $RC_MUT -eq 124 ] || [ $RC_MUT -eq 143 ] || [ "${DONE:-0}" -lt "$TOTAL_MUT" ]; then
      R_MUTATION="FAIL (incomplete: ${CHECKED}/${TOTAL_MUT} mutants judged before the ${MUTATION_BUDGET}s cap; an unfinished mutation pass proves nothing)"
      OVERALL=1
    elif [ "$SCORE" -lt "$MUT_SCORE" ]; then
      R_MUTATION="FAIL (mutation score ${SCORE}% < ${MUT_SCORE}%: ${KILLED} killed, ${SURVIVED} survived, ${TIMEOUTS} timeout, ${SUSPICIOUS} suspicious, ${NOT_COVERED} not covered, ${MUT_SECONDS}s; survivor list in $MUTDIR/survived.txt)"
      OVERALL=1
    else
      R_MUTATION="PASS (${TOTAL_MUT} mutants judged in ${MUT_SECONDS}s: ${KILLED} killed, score ${SCORE}%, ${SURVIVED} survived, ${TIMEOUTS} timeout, ${SUSPICIOUS} suspicious, ${NOT_COVERED} not covered)"
    fi
  fi
  echo "phase 3 mutation: $R_MUTATION"
fi

TOTAL=$(( $(date +%s) - T_START ))
echo
echo "==================== RELEASE CHECK SUMMARY ===================="
echo "fast gate     : $R_FAST"
echo "contract      : $R_CONTRACT"
echo "mutation      : $R_MUTATION"
echo "total time    : ${TOTAL}s"
echo "artifacts     : $SCRATCH (gitignored)"
if [ $OVERALL -ne 0 ]; then
  echo "RELEASE CHECK: FAIL"
  exit $OVERALL
fi
if [ $CONTRACT_BLOCKED -ne 0 ]; then
  echo "RELEASE CHECK: BLOCKED (infrastructure or an unverifiable pass verdict, exit 3) - re-run: bash scripts/release-check.sh --only contract; a BLOCKED must never be reported as PASS"
  exit 3
fi
echo "RELEASE CHECK: PASS"
exit 0
