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

DSN precedence (highest first), then written back into DATABASE_URL:
  1. TEST_DATABASE_URL - explicit scratch DSN, used verbatim
  2. DATABASE_URL      - only if it is already a *_test database off loopback
  3. TEST_DSN_DEFAULT  - the standard workspace-local scratch DSN
A production/Neon URL is rejected outright: a test suite never touches the
live database (knowledge/local-postgres.md).
"""

import os
import socket
from collections.abc import AsyncIterator
from urllib.parse import urlparse

import asyncpg
import db
import httpx
import pytest
import pytest_asyncio

TEST_DSN_DEFAULT = "postgres://clinic@127.0.0.1:5433/clinic_test"
TEST_API_KEY = "u2a-scratch-key"
LOOPBACK_HOSTS = {"127.0.0.1", "localhost", "::1"}

# From knowledge/local-postgres.md: the durable shim cluster is controlled by
# pg-local.sh (data dir /workspace/.local/pgdata, port 5433), so a dead test DB
# is self-fixing from the message alone.
PG_START_COMMAND = (
    "bash /workspace/multiagent/tools/pg-local.sh ensure   # init if needed + start + role/db\n"
    "bash /workspace/multiagent/tools/pg-local.sh status  # expect: PG UP 127.0.0.1:5433"
)

# bookings references slots, so the wipe cascades; RESTART IDENTITY keeps every
# run identical instead of drifting sequence values between tests.
APP_TABLES = ("bookings", "idempotency_keys", "rate_limit_attempts", "slots")
RESET_SQL = "TRUNCATE " + ", ".join(APP_TABLES) + " RESTART IDENTITY CASCADE"


def _host_port(dsn: str) -> tuple[str, int]:
    parsed = urlparse(dsn)
    return parsed.hostname or "127.0.0.1", parsed.port or 5433


def _database(dsn: str) -> str:
    return (urlparse(dsn).path or "").lstrip("/")


def resolve_test_dsn() -> str:
    """Pick the scratch DSN the suite is allowed to use (see precedence above)."""
    explicit = os.environ.get("TEST_DATABASE_URL", "").strip()
    if explicit:
        return explicit
    ambient = os.environ.get("DATABASE_URL", "").strip()
    if (
        ambient
        and _host_port(ambient)[0] in LOOPBACK_HOSTS
        and _database(ambient).endswith("_test")
    ):
        return ambient
    return TEST_DSN_DEFAULT


def _reject_production_dsn(dsn: str) -> str:
    host = _host_port(dsn)[0]
    if "neon.tech" in host:
        raise RuntimeError(
            f"refusing to run tests against the production Neon host ({host}); "
            "set TEST_DATABASE_URL to a disposable scratch database "
            "(knowledge/local-postgres.md)."
        )
    return dsn


TEST_DSN = _reject_production_dsn(resolve_test_dsn())
os.environ["DATABASE_URL"] = TEST_DSN
os.environ.setdefault("API_KEY", TEST_API_KEY)


@pytest.fixture(scope="session", autouse=True)
def postgres_reachable() -> None:
    """Fail the whole session, loudly, when the test Postgres is down.

    Dependency-free: a stdlib TCP connect, because pg_isready does not exist in
    this workspace and trusting it silently downgraded the suite before.
    """
    host, port = _host_port(TEST_DSN)
    try:
        with socket.create_connection((host, port), timeout=10):
            return
    except OSError as exc:
        raise RuntimeError(
            f"test DB: Postgres UNREACHABLE at {host}:{port} ({exc}). "
            "Start the workspace-local cluster (knowledge/local-postgres.md path A), "
            "then re-run:\n"
            f"  {PG_START_COMMAND}\n"
            "See /workspace/multiagent/knowledge/local-postgres.md."
        ) from exc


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
