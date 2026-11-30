"""Smoke test: the FastAPI app object imports and its OpenAPI schema builds.

Single responsibility - prove the ASGI app constructs with no database.
The asyncpg pool opens only inside the lifespan, so importing the module
and generating the schema touches no DB and needs no env values.
The api/ directory is on pytest's pythonpath (see [tool.pytest.ini_options])
because api/server.py imports its sibling module as `from db import ...`.
"""

from server import app

DOCUMENTED_PATHS = {"/", "/slots", "/bookings", "/bookings/{booking_id}", "/reset"}


def test_openapi_schema_builds_without_database() -> None:
    schema = app.openapi()
    assert schema["openapi"].startswith("3.")
    assert DOCUMENTED_PATHS.issubset(set(schema["paths"]))
