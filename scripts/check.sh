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
# The probe checks the endpoint that is actually configured (critic finding F3):
# host, port, user and database are parsed from TEST_DATABASE_URL, then
# DATABASE_URL, then the standard workspace-local test DSN 127.0.0.1:5433 /
# clinic / clinic_test - the same precedence as tests/conftest.py. pg_isready is
# installed here (/usr/bin/pg_isready), so it does the reachability check.
# Unreachable Postgres fails this gate outright, echoing the control script that
# starts the shimmed cluster. Port 5433 is the workspace cluster; 5432 belongs to
# the phone and is not used here.
test_dsn=${TEST_DATABASE_URL:-${DATABASE_URL:-postgres://clinic@127.0.0.1:5433/clinic_test}}
rest=${test_dsn#*://}
db=${rest#*/}
[ "$db" = "$rest" ] && db=""
db=${db%%\?*}
case "$rest" in
  *@*) userinfo=${rest%%@*}; user=${userinfo%%:*}; hostport=${rest##*@} ;;
  *)   user=""; hostport=$rest ;;
esac
hostport=${hostport%%/*}   # drop /dbname before splitting host:port
host=${hostport%%:*}
port=${hostport##*:}
[ "$port" = "$hostport" ] && port=5433
[ -n "$host" ] || host=127.0.0.1
[ -n "$db" ] || db=clinic_test
probe_args=(-h "$host" -p "$port" -d "$db")
[ -n "$user" ] && probe_args+=(-U "$user")
# -t 10 plus one retry: tolerance for a cluster that is still starting up
# (pg-local.sh ensure can take several seconds). A live cluster is never called
# UNREACHABLE because of a slow first backend.
probe_out=$(pg_isready "${probe_args[@]}" -t 10 2>&1)
probe_rc=$?
if [ $probe_rc -ne 0 ]; then
  sleep 2
  probe_out=$(pg_isready "${probe_args[@]}" -t 10 2>&1)
  probe_rc=$?
fi
if [ $probe_rc -eq 0 ]; then
  echo "test DB: Postgres ${host}:${port} (${probe_out})"
else
  status=1
  echo "test DB: Postgres UNREACHABLE ${host}:${port} (${probe_out})"
  echo "Start the shimmed workspace cluster, then re-run:"
  echo "  bash /workspace/multiagent/tools/pg-local.sh ensure"
fi
if command -v pytest >/dev/null 2>&1; then pytest; rc=$?; else
  uv run pytest; rc=$?; fi
[ $rc -eq 0 ] || status=1
echo "pytest: $rc"

if [ $status -eq 0 ]; then
  echo "DONE: check.sh exit 0"
else
  echo "NOT DONE: check.sh exit 1 — see failures above"
fi
exit $status
