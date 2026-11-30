"""Shared fixtures: the real app against a real Postgres test database.

Backend (REVISED DECISION 2026-11-30, run 20261130-tdd-adoption - supersedes the
abandoned SQLite dialect-parity plan): tests run against REAL Postgres only -
the workspace-local PostgreSQL 18.7 cluster (path A of knowledge/local-postgres.md,
SysV shim + pgtest role) on 127.0.0.1:5433. Port 5432 is the phone's Termux
server and is not used by this suite. api/db.py carries a single asyncpg backend
and reads DATABASE_URL, so this module assigns DATABASE_URL to the disposable
test DSN before the app's pool opens. There is no sqlite dependency and no skip
path: an unreachable Postgres fails the session and prints the exact command
that starts the server.

DSN precedence now lives in ONE place, tests/dsn_env.py, because scripts/check.sh's
pg_isready probe has to resolve the same database (critic finding F-1: the bash
probe used to re-parse the URLs itself while claiming parity). Stated here for
readers only - the code is dsn_env.resolve_test_dsn:
  1. TEST_DATABASE_URL - explicit scratch DSN, used verbatim, but refused outright
                         unless it is loopback or a unix socket (finding F-2)
  2. DATABASE_URL      - only if it is already a *_test database off loopback
  3. TEST_DSN_DEFAULT  - the standard workspace-local scratch DSN
A production URL is rejected, never quietly used: a test suite never touches the
live database (knowledge/local-postgres.md).
"""

import os
import socket
from collections.abc import AsyncIterator

import asyncpg
import db
import httpx
import pytest
import pytest_asyncio
from dsn_env import (
    DEFAULT_UNIX_SOCKET_DIRS,
    PgTarget,
    ProductionDatabaseError,
    parse_pg_target,
    resolve_test_dsn,
)

TEST_API_KEY = "u2a-scratch-key"

# From knowledge/local-postgres.md: the durable shim cluster is controlled by
# pg-local.sh (data dir /workspace/.local/pgdata, port 5433). One command only,
# the same one scripts/check.sh prints (critic finding F-3); `run` is the mode
# built for a persistent background task, which is the only start that survives a
# shell in this workspace.
PG_START_COMMAND = "bash /workspace/multiagent/tools/pg-local.sh run"
SOCKET_TIMEOUT_SECONDS = 10

# bookings references slots, so the wipe cascades; RESTART IDENTITY keeps every
# run identical instead of drifting sequence values between tests.
APP_TABLES = ("bookings", "idempotency_keys", "rate_limit_attempts", "slots")
RESET_SQL = "TRUNCATE " + ", ".join(APP_TABLES) + " RESTART IDENTITY CASCADE"

try:
    TEST_DSN, AMBIENT_DSN_NOTE = resolve_test_dsn()
except ProductionDatabaseError as exc:
    print(f"test DB: {exc}")
    raise
if AMBIENT_DSN_NOTE:
    print(f"test DB: {AMBIENT_DSN_NOTE}")
TEST_TARGET = parse_pg_target(TEST_DSN)

os.environ["DATABASE_URL"] = TEST_DSN
os.environ.setdefault("API_KEY", TEST_API_KEY)


def _connect_tcp(target: PgTarget) -> str | None:
    """None when the TCP endpoint answers; otherwise the reason it did not."""
    try:
        with socket.create_connection((target.host, target.port), timeout=SOCKET_TIMEOUT_SECONDS):
            return None
    except OSError as exc:
        return f"{target.host}:{target.port} ({exc})"


def _connect_unix(target: PgTarget) -> str | None:
    """None when a Postgres socket directory answers; otherwise the last reason seen."""
    if target.socket_dir:
        candidates = [target.socket_dir]
    else:
        candidates = list(DEFAULT_UNIX_SOCKET_DIRS)
    last_reason = "no unix socket directory configured"
    for directory in candidates:
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                sock.settimeout(SOCKET_TIMEOUT_SECONDS)
                sock.connect(target.socket_path(directory))
            return None
        except OSError as exc:
            last_reason = f"{target.socket_path(directory)} ({exc})"
    return last_reason


def connect_target(target: PgTarget) -> str | None:
    """Probe the resolved endpoint with the stdlib: None means reachable."""
    if target.is_unix_socket:
        return _connect_unix(target)
    return _connect_tcp(target)


@pytest.fixture(scope="session", autouse=True)
def postgres_reachable() -> None:
    """Fail the whole session, loudly, when the test Postgres is down.

    Dependency-free: a stdlib socket connect of the endpoint tests/dsn_env.py
    resolved, so a bare `pytest` run refuses on its own. pg_isready IS installed
    here (/usr/bin/pg_isready) and is what scripts/check.sh probes; conftest does
    not depend on it, but both sides probe the same host, port and database.
    """
    reason = connect_target(TEST_TARGET)
    if reason is None:
        return
    raise RuntimeError(
        f"test DB: Postgres UNREACHABLE at {TEST_TARGET.describe()} ({reason}). "
        "Start the workspace-local cluster (knowledge/local-postgres.md path A) as a "
        "persistent background task, then re-run:\n"
        f"  {PG_START_COMMAND}\n"
        "See /workspace/multiagent/knowledge/local-postgres.md."
    )


@pytest_asyncio.fixture(loop_scope="session", scope="session")
async def db_pool() -> AsyncIterator[asyncpg.Pool]:
    """Open the app's own asyncpg pool once per session (schema ensured inside)."""
    pool = await db.get_pool()
    try:
        yield pool
    finally:
        await db.close_pool()


@pytest_asyncio.fixture(loop_scope="session")
async def clean_tables(db_pool: asyncpg.Pool) -> None:
    """Independent state for every test: wipe all app tables through that pool."""
    async with db_pool.acquire() as con:
        await con.execute(RESET_SQL)


@pytest_asyncio.fixture(loop_scope="session")
async def api_client(clean_tables: None) -> AsyncIterator[httpx.AsyncClient]:
    """HTTP client wired straight into the ASGI app (no socket, no TestClient).

    ASGITransport does not run the app's lifespan, which is why db_pool opens
    and closes the pool for the session instead.
    """
    import server  # after the env vars above, so API_KEY is the suite's own value

    transport = httpx.ASGITransport(app=server.app)
    async with httpx.AsyncClient(transport=transport, base_url="http://booking.test") as client:
        yield client


@pytest.fixture(scope="session")
def headers() -> dict[str, str]:
    """The key the app is actually configured with, sent as the SPA sends it."""
    import server

    return {"X-API-Key": server.API_KEY}
