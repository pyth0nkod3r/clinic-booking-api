"""The one DSN rule for the test gate, shared by tests/conftest.py and the
pg_isready probe in scripts/check.sh.

Written after critic finding F-1 (CRITIC-U2.md): the bash probe used to re-parse
TEST_DATABASE_URL / DATABASE_URL on its own while claiming parity with conftest,
so a production DATABASE_URL in the environment failed the gate while the suite
quietly passed against the scratch cluster. One module, one precedence, both
callers - the two can no longer drift.

Precedence (highest first):
  1. TEST_DATABASE_URL  explicit scratch DSN. Refused outright unless the host is
                        loopback or a unix socket.
  2. DATABASE_URL       accepted only when it is already loopback AND names a
                        *_test database; anything else is ignored with a note. The
                        ambient environment may never retarget the test gate.
  3. TEST_DSN_DEFAULT   the workspace scratch DSN: 127.0.0.1:5433, role clinic,
                        database clinic_test (knowledge/local-postgres.md).

Gate 9 (security): "loopback or unix socket" is the production test, not the
string "neon.tech" - finding F-2. This suite has no supported deployment against
a network Postgres, so any other host is refused as production instead of merely
failing to connect, and the refusal reads the same from the suite and from the
gate.

Run as a module (``python -m dsn_env``) to get the resolved probe target as one
line of UNIT SEPARATOR (0x1f) fields - status, host, port, database, user, socket
directory, note. That delimiter is not bash whitespace, so an empty field (the
usual empty socket directory or note) stays a field instead of shifting the rest.
scripts/check.sh reads the line and hands the endpoint to pg_isready, which stays
the actual reachability probe.
"""

from __future__ import annotations

import os
from collections.abc import Mapping
from dataclasses import dataclass
from urllib.parse import parse_qs, urlparse

TEST_DSN_DEFAULT = "postgres://clinic@127.0.0.1:5433/clinic_test"
SCRATCH_PORT = 5433  # 5432 belongs to the phone's Termux server, never this suite
SCRATCH_DATABASE = "clinic_test"
LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})
TEST_DATABASE_SUFFIX = "_test"
FIELD_SEPARATOR = "\x1f"  # not bash IFS whitespace: empty fields are not collapsed
# A unix-socket DSN has to name its directory (postgres:///db?host=/var/run/postgresql);
# this fallback is the Debian/Postgres default, and nothing here ever creates a file.
DEFAULT_UNIX_SOCKET_DIRS = ("/var/run/postgresql",)


class ProductionDatabaseError(RuntimeError):
    """The configured DSN points at a database a test run is not allowed to touch."""


@dataclass(frozen=True)
class PgTarget:
    """Where a DSN asks Postgres to connect."""

    scheme: str
    host: str
    port: int
    database: str
    user: str
    socket_dir: str

    @property
    def is_unix_socket(self) -> bool:
        """True when the DSN names a socket directory or carries no host at all."""
        return bool(self.socket_dir) or not self.host

    @property
    def is_allowed_host(self) -> bool:
        """Loopback or unix socket: the only hosts this suite may connect to."""
        return self.is_unix_socket or self.host in LOOPBACK_HOSTS

    def describe(self) -> str:
        """Human form used in every failure message so the two callers match."""
        if self.is_unix_socket:
            directory = self.socket_dir or "default socket directory"
            return f"unix socket {directory} port {self.port}"
        return f"{self.host}:{self.port}"

    def socket_path(self, directory: str) -> str:
        """Postgres' per-directory socket file name."""
        return os.path.join(directory, f".s.PGSQL.{self.port}")

    def redacted(self) -> str:
        """The DSN with any password removed - safe to print into a gate log."""
        userinfo = f"{self.user}@" if self.user else ""
        endpoint = self.socket_dir or self.host
        return f"{self.scheme}://{userinfo}{endpoint}:{self.port}/{self.database}"


def parse_pg_target(dsn: str) -> PgTarget:
    """Split a Postgres DSN into scheme, host, port, database, user and socket directory."""
    parsed = urlparse(dsn)
    socket_dir = (parse_qs(parsed.query).get("host") or [""])[0]
    return PgTarget(
        scheme=parsed.scheme or "postgres",
        host=parsed.hostname or "",
        port=parsed.port or SCRATCH_PORT,
        database=(parsed.path or "").lstrip("/") or SCRATCH_DATABASE,
        user=parsed.username or "",
        socket_dir=socket_dir,
    )


def _is_scratch_database(database: str) -> bool:
    """The *_test naming rule that applies to the ambient DATABASE_URL."""
    return database == SCRATCH_DATABASE or database.endswith(TEST_DATABASE_SUFFIX)


def _ambient_is_unusable(ambient: str) -> bool:
    """An ambient DATABASE_URL is usable only if it is already a loopback *_test DB."""
    if not ambient:
        return False
    target = parse_pg_target(ambient)
    return not (target.is_allowed_host and _is_scratch_database(target.database))


def _production_refusal(target: PgTarget) -> ProductionDatabaseError:
    """The one wording every caller shows when a DSN is refused as production.

    The target is printed redacted: a refused DSN may carry a live password and
    this message ends up in gate logs.
    """
    return ProductionDatabaseError(
        "refusing production database: TEST_DATABASE_URL points at "
        f"{target.describe()} ({target.redacted()}). Tests only ever run against "
        "loopback Postgres (127.0.0.1, localhost, ::1) or a unix socket. Point "
        "TEST_DATABASE_URL at a disposable *_test database such as the workspace "
        f"scratch cluster ({TEST_DSN_DEFAULT}); see knowledge/local-postgres.md."
    )


def resolve_test_dsn(env: Mapping[str, str] | None = None) -> tuple[str, str]:
    """Return (dsn, note): the DSN the suite may use, and why another one was not.

    note is non-empty only when an ambient DATABASE_URL was rejected. Raises
    ProductionDatabaseError for an explicit non-loopback TEST_DATABASE_URL.
    """
    environ = os.environ if env is None else env
    explicit = environ.get("TEST_DATABASE_URL", "").strip()
    if explicit:
        target = parse_pg_target(explicit)
        if not target.is_allowed_host:
            raise _production_refusal(target)
        return explicit, ""

    ambient = environ.get("DATABASE_URL", "").strip()
    if ambient and not _ambient_is_unusable(ambient):
        return ambient, ""
    if ambient:
        note = (
            f"ambient DATABASE_URL rejected (host not loopback or database not "
            f"*{TEST_DATABASE_SUFFIX}); using the scratch default {TEST_DSN_DEFAULT}"
        )
        return TEST_DSN_DEFAULT, note
    return TEST_DSN_DEFAULT, ""


def probe_fields() -> list[str]:
    """Fields for scripts/check.sh: status, host, port, db, user, socket dir, note."""
    dsn, note = resolve_test_dsn()
    target = parse_pg_target(dsn)
    return [
        "ok",
        target.host,
        str(target.port),
        target.database,
        target.user,
        target.socket_dir,
        note,
    ]


if __name__ == "__main__":
    try:
        resolved = probe_fields()
    except ProductionDatabaseError as error:
        print(FIELD_SEPARATOR.join(["refused", "", "", "", "", "", str(error)]))
        raise SystemExit(2) from error
    print(FIELD_SEPARATOR.join(resolved))
