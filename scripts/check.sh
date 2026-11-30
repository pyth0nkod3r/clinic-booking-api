#!/usr/bin/env bash
# Definition of done. Exit 0 = done. NO Docker. No live-DB hard dependency.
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
# DB backend selection: no live-DB hard dependency.
# F3 fix: probe the endpoint ACTUALLY configured in DATABASE_URL (scheme,
# user, host, port, db parsed with POSIX parameter expansion; the URL value
# is never echoed). The plain localhost probe runs only when DATABASE_URL is
# unset. Unreachable Postgres still falls back to SQLite exactly as before.
pg_probe() {
  if [ -z "${DATABASE_URL:-}" ]; then
    pg_isready -q 2>/dev/null
    return $?
  fi
  rest=${DATABASE_URL#*://}
  creds=${rest%%/*}
  db=${rest#*/}
  [ "$db" = "$rest" ] && db=""
  db=${db%%\?*}
  case "$creds" in
    *@*) user=${creds%%@*}; hostport=${creds##*@} ;;
    *) user=""; hostport=$creds ;;
  esac
  host=${hostport%%:*}
  port=${hostport##*:}
  [ "$port" = "$hostport" ] && port=5432
  [ -n "$host" ] || host=localhost
  probe_args=(-q -h "$host" -p "$port")
  [ -n "$db" ] && probe_args+=(-d "$db")
  [ -n "$user" ] && probe_args+=(-U "$user")
  pg_isready "${probe_args[@]}" 2>/dev/null
}
if command -v pg_isready >/dev/null 2>&1 && pg_probe; then
  echo "test DB: Postgres/Neon (DATABASE_URL endpoint reachable)"
else
  echo "test DB: SQLite fallback (no reachable Postgres in this environment)"
  export TEST_DB_BACKEND=sqlite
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
