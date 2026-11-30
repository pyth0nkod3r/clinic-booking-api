#!/usr/bin/env bash
# Definition of done. Exit 0 = done. NO Docker. The test DB is real Postgres.
# Template: CONSTITUTION.md §6 (mypy target for this project is api/, not app/).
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

echo "== 4/4 pytest (quiet + fail-fast via [tool.pytest.ini_options] addopts) =="
# Test DB backend: REAL Postgres only - api/db.py carries one asyncpg backend and
# reads DATABASE_URL, which tests/conftest.py points at the scratch test database.
# Shared rule (critic finding F-1): this probe no longer re-parses any URL. It asks
# tests/dsn_env.py - the exact module conftest.py uses - which DSN the suite is
# allowed to use, then probes that endpoint with pg_isready, so the gate and the
# suite cannot resolve two different databases. The rule in one line: explicit
# TEST_DATABASE_URL (refused outright unless loopback or a unix socket, finding
# F-2); else DATABASE_URL only when it is already loopback and names a *_test
# database; else the scratch default postgres://clinic@127.0.0.1:5433/clinic_test.
# A production DATABASE_URL in the ambient environment is therefore ignored with a
# note, never probed and never the test DB. 5433 is the workspace cluster; 5432
# belongs to the phone and is not used here.
export PYTHONPATH="$PWD/tests${PYTHONPATH:+:$PYTHONPATH}"
if command -v uv >/dev/null 2>&1; then dsn_cmd=(uv run python -m dsn_env); else
  dsn_cmd=(python3 -m dsn_env); fi
dsn_line=$("${dsn_cmd[@]}")
dsn_rc=$?
# 0x1f field separator, not whitespace: bash collapses runs of whitespace IFS, and
# an empty socket-directory field would otherwise swallow the note that follows it.
IFS=$'\x1f' read -r dsn_status host port db user socket_dir note <<< "$dsn_line"
if [ -n "$note" ]; then echo "test DB: $note"; fi

if [ $dsn_rc -ne 0 ] || [ "$dsn_status" != "ok" ]; then
  status=1
  echo "test DB: DSN RULE REFUSED (tests/dsn_env.py exit $dsn_rc): ${note:-$dsn_line}"
  echo "pytest: SKIPPED (the DSN rule refused before any test could run)"
else
  probe_args=()
  if [ -n "$socket_dir" ]; then probe_args+=(-h "$socket_dir")
  elif [ -n "$host" ]; then probe_args+=(-h "$host"); fi
  probe_args+=(-p "$port" -d "$db")
  [ -n "$user" ] && probe_args+=(-U "$user")
  # pg_isready exit codes: 0 accepting, 1 rejecting (contactable but refusing, e.g.
  # too many connections), 2 no response, 3 no information. Anything but 0 fails
  # this gate. Code 2 gets one retry with a 10s timeout because the shimmed cluster
  # can still be forking its first backend; codes 1 and 3 fail immediately.
  if ! command -v pg_isready >/dev/null 2>&1; then
    status=1
    echo "test DB: pg_isready not installed (expected /usr/bin/pg_isready); cannot probe"
  else
    probe_out=$(pg_isready "${probe_args[@]}" -t 10 2>&1)
    probe_rc=$?
    if [ $probe_rc -eq 2 ]; then
      sleep 2
      probe_out=$(pg_isready "${probe_args[@]}" -t 10 2>&1)
      probe_rc=$?
    fi
    case $probe_rc in
      0) reason="accepting connections" ;;
      1) reason="rejecting connections" ;;
      2) reason="no response" ;;
      *) reason="unknown status" ;;
    esac
    if [ $probe_rc -eq 0 ]; then
      echo "test DB: Postgres ${host:-$socket_dir}:${port} (${probe_out})"
    else
      status=1
      echo "test DB: Postgres UNREACHABLE ${host:-$socket_dir}:${port} (pg_isready rc=${probe_rc}: ${reason}; ${probe_out})"
      echo "Start the shimmed workspace cluster as a persistent background task, then re-run:"
      echo "  bash /workspace/multiagent/tools/pg-local.sh run"
    fi
  fi
  if command -v pytest >/dev/null 2>&1; then pytest; rc=$?; else
    uv run pytest; rc=$?; fi
  [ $rc -eq 0 ] || status=1
  echo "pytest: $rc"
fi

if [ $status -eq 0 ]; then
  echo "DONE: check.sh exit 0"
else
  echo "NOT DONE: check.sh exit 1 — see failures above"
fi
exit $status
