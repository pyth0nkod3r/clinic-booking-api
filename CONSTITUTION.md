# Project Constitution — TDD Engineering Discipline (reusable template)

> Copy this file into a project as `CONSTITUTION.md` (or keep under `docs/`).
> Adopted from the companion repo of "Test-Driven Backend Development with
> Claude Code" (dannyude/tdd-backend-claude-code, shop-api). We adopt its
> **engineering discipline only** — NOT its Claude Code tooling. This template
> is tool-agnostic and pairs with the Code-Quality Gates v4 document
> (`knowledge/code-quality.md`), which remains the authoritative quality floor.
> This constitution ADDS the TDD loop and a single "definition of done" on top
> of gates 1-15; it does not replace them.

Authority order for any conflict:
1. Code-Quality Gates v4 (15 gates) — authoritative, machine config wins.
2. Dependency & Database Policy (stdlib-first, Postgres universal, SQLite
   fallback, NO Docker).
3. This constitution (TDD discipline, layered contract, done-script).

---

## 1. TDD rules (the red/green/refactor loop is formal)

For every behavior change in the unit's scope:

1. **Tests first.** No implementation or refactor lands before a *failing* test
   exists. The unit's tests are written or extended first and observed failing.
2. **Fail for the right reason.** The pre-implementation failure must be an
   assertion failure or the expected wrong status/response — NEVER an
   ImportError, missing fixture, missing dependency, or setup error. A
   collection/setup error means the RED state is not yet valid; fix the
   harness, not the assertion, before proceeding.
3. **Never loosen to pass.** A test is never edited, skipped, marked xfail,
   or weakened to make it pass. If a test is wrong, fix it deliberately and
   document the correction in the same commit's message; the original intent
   (the behavior being protected) must still be covered.
4. **Test behaviour, not internals.** Tests drive the API through the client
   fixture (httpx/TestClient-style) or call service-layer functions
   directly. Never import or assert on private/internal helpers.
5. **Mock only external HTTP and time.** The only external seams mocked are
   outbound HTTP calls and clock/time. Everything else — including the
   database layer (via the configured test DB or the SQLite fallback below) —
   runs for real.
6. **Red/Green/Refactor loop.** RED: minimal failing test. GREEN: minimal
   implementation to pass. REFACTOR: clean up only while green. A unit is not
   done until its refactors have been performed (gate 1 single-responsibility
   tests, gate 2 flat guard clauses, gate 4 error-handling boundaries).
7. **TDD-lite boundary classes.** Any behavior change names and tests at
   minimum the boundary inputs: empty, null/None, single-element, huge,
   unicode, and concurrent-duplicate (race). Where a class is inapplicable,
   say so explicitly in the done criteria (named N/A, not silent).

## 2. Layered-architecture contract

- **Routers (HTTP layer only).** Parse input, authenticate/authorise, call
  exactly one service function, return a response schema. No business rules,
  no SQL, no framework-coupled logic.
- **Services (business rules).** Pure orchestration of domain rules; may
  call the models/data-access layer. No framework (router/ASGI) imports.
- **Models (data access).** ORM/database objects and queries only.
- **Schemas (contracts).** Request/response models. Field types and
  validation live here, not in routers.
- **Error-code style.** Business errors are raised as
  `HTTPException(status_code=..., detail={"code": "UPPER_SNAKE_CASE"})`
  (or the project's ApiError equivalent that serialises to the same
  shape). Codes are UPPER_SNAKE_CASE machine identifiers; the human
  message rides alongside, never in the code slot.
- Legacy code: where the existing project violates this layout, a unit may
  *move* code but must not *silently change* behavior; the move is itself
  driven by its existing tests (tests green before and after the move).

## 3. Definition of done

> **Done = `bash scripts/check.sh` exits 0.**

`scripts/check.sh` (the done-script) is the single definition of done and maps
onto gate 1 (each test has exactly one responsibility — enforced structurally
by test naming) and gate 14 (version/contract discipline — pin versions,
lock files, no ad-hoc dependency churn). Builder self-certifies gates 1-15
in its closing paragraph AND adds one line: `check.sh exit 0` (with the
pass/fail counts from its output).

Done-script invariants:
- Fast gate: runs in well under a couple of minutes on a cold start.
- NO Docker. No compose, no image build.
- No live-DB hard dependency. Tests must run against the local Postgres/Neon
  test branch when reachable, else fall back to in-memory/file SQLite (or the
  configured test backend) and the suite stays green without a network DB.
- Graceful degradation is explicit: the script prints which backend it used;
  skipping the DB-dependent suite is NEVER allowed silently — the DB tests
  always run, on whichever eligible backend is available.
- Style authority for Python: PEP8 via ruff (`ruff check` + `ruff format
  --check`).

## 4. Harness enforcement mapping

The source repo enforces its intent with Claude Code hooks that this harness
does not have (`.claude/settings.json` PreToolUse/Stop hooks, a `.tdd-phase`
marker file, `$CLAUDE_PROJECT_DIR`). The same intent is enforced through our
own control points:

| Source mechanism | Our control point |
|---|---|
| PreToolUse hook: block edits that violate TDD rules | **Planner spec.** Every task spec states RED expectations and lists which boundary tests must exist before implementation; the builder is not allowed to start code until the failing tests are written and observed failing (recorded in the spec's done criteria). |
| PreToolUse hook: block reading `.env`/secrets | **Builder/critic guardrail.** Sub-agents never read `.env` or any secret file; credentials are passed in only via environment variables set by the orchestrator, and task specs list required env var NAMES (never values). |
| `.tdd-phase` marker file (RED/GREEN state) | **Phase in task/checkpoint state.** Each unit records its phase (`RED`, `GREEN`, `REFACTOR`, `DONE`) in its task file/checkpoint notes; a unit cannot be marked DONE while a spec'd behavior is still at RED, and the critic verifies the checkpoint against actual `git diff` before approving. |
| Stop hook: no stopping while checks are red | **Critic gate.** Critic runs the QA pass (including `scripts/check.sh`) before any approval; no unit closes on a red check. |
| Orchestrator-only commits/push | **Orchestrator pre-push QA.** Sub-agents never commit or push; orchestrator runs the pre-push QA gate (check.sh + critic sign-off + gate self-certification present) and commits with `[run <runid>]` markers only. |
| Gates 1-15 | Unchanged; builder self-certifies in the closing paragraph, critic audits the certification against evidence. |

Commit/push rules: orchestrator handles ALL git, every commit tagged
`[run <runid>]`, critic QA (including check.sh exit 0) precedes any push.

## 5. Deeper pre-release pass (optional, NOT the fast done-gate)

- **Property-based contract fuzzing** (Schemathesis-style): run against the
  service's OpenAPI/contract to shake out undocumented behavior; pre-release
  only.
- **Mutation testing** (mutmut-style): sample-based mutation pass to verify
  the test suite actually detects faults; pre-release only.
- These tools run SEPARATELY from `scripts/check.sh`, are opt-in per release
  plan, and their results are recorded in the run's checkpoint state. A red
  fast gate never blocks on these, but a release is not finalised without
  recording their outcome (or an explicit documented waiver in the run).

## 6. Ready-to-copy `scripts/check.sh`

Place at `<project>/scripts/check.sh`. Honors: NO-DOCKER, no live-DB hard
dependency (Postgres/Neon test branch if reachable, else SQLite fallback),
PEP8 via ruff, and the TDD gate that tests were written before the
implementation (evidenced by the unit's checkpoint, checked by the critic).

```bash
#!/usr/bin/env bash
# Definition of done. Exit 0 = done. NO Docker. No live-DB hard dependency.
set -uo pipefail   # deliberately NOT -e: we aggregate and report

cd "$(dirname "$0")/.."

status=0

echo "== 1/4 ruff check (PEP8, line-length 100) =="
if command -v ruff >/dev/null 2>&1; then ruff check; rc=$?; else
  uv run ruff check; rc=$?; fi
[ $rc -eq 0 ] || status=1
echo "ruff check: $rc"

echo "== 2/4 ruff format --check =="
if command -v ruff >/dev/null 2>&1; then ruff format --check; rc=$?; else
  uv run ruff format --check; rc=$?; fi
[ $rc -eq 0 ] || status=1
echo "ruff format --check: $rc"

echo "== 3/4 mypy on api/ (typed core; degrade gracefully if not configured) =="
if grep -q "\[tool.mypy\]" pyproject.toml 2>/dev/null || [ -f mypy.ini ]; then
  if command -v mypy >/dev/null 2>&1; then mypy api; rc=$?; else
    uv run mypy api; rc=$?; fi
  [ $rc -eq 0 ] || status=1
  echo "mypy: $rc"
else
  echo "mypy: SKIPPED (no [tool.mypy] / mypy.ini in project; configure in the config unit)"
fi

echo "== 4/4 pytest -q -x =="
# DB backend selection: no live-DB hard dependency.
# If a Postgres/Neon test branch URL is present and reachable, use it;
# otherwise fall back to SQLite so the suite still runs in this container.
if [ -n "${DATABASE_URL:-}" ] && command -v pg_isready >/dev/null 2>&1 \
   && pg_isready -q 2>/dev/null; then
  echo "test DB: Postgres/Neon (DATABASE_URL reachable)"
else
  echo "test DB: SQLite fallback (no reachable Postgres in this environment)"
  export TEST_DB_BACKEND=sqlite
fi
if command -v pytest >/dev/null 2>&1; then pytest -q -x; rc=$?; else
  uv run pytest -q -x; rc=$?; fi
[ $rc -eq 0 ] || status=1
echo "pytest: $rc"

if [ $status -eq 0 ]; then
  echo "DONE: check.sh exit 0"
else
  echo "NOT DONE: check.sh exit 1 — see failures above"
fi
exit $status
```

Integration notes for the copying project:
- Adjust the source directories in the mypy step to the project's app
  package (here `app/`; for clinic-booking-py it is `api/`).
- The SQLite fallback must be wired in the test fixtures (conftest) so the
  suite genuinely runs on either backend — not silently skipped.
- If the project uses uv, keep the `uv run` fallbacks; add ruff/mypy/pytest
  as dev-dependencies in `pyproject.toml` so the fast gate is reproducible.
- Schemathesis/mutmut are NOT in this script; they live in a separate
  pre-release script (`scripts/release-check.sh`) run by the orchestrator
  before finalising a release, never by the builder as part of the fast gate.
