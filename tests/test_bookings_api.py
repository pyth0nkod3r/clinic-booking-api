"""API boundary behaviours ported from test/e2e.py (U2a, run 20261130-tdd-adoption).

Characterisation tests: api/server.py already implements everything below (U1
finding F6), so the honest TDD phase is "lock existing behaviour", not driving
new code from a failing test. Any assertion that fails here is a genuine RED
for the critic to triage - tests are never loosened to pass.

Every assertion goes through the HTTP surface only (status code + JSON body);
nothing inspects db.py internals. One behaviour per test (gate 1).

Ported from test/e2e.py: auth 401, malformed JSON 400, invalid slot payload
400, reset+book 201 with the slot then booked, double booking 409, unknown
booking id 404. The rest of the e2e suite (idempotency replay, cursor
pagination, DELETE cancellation, CORS preflight, the 12-way race) is unit U2b.
"""

from datetime import UTC, datetime, timedelta

import httpx
import pytest

pytestmark = pytest.mark.asyncio(loop_scope="session")


def _iso_z(moment: datetime) -> str:
    return moment.isoformat().replace("+00:00", "Z")


def future_slot(slot_id: str, provider: str = "Dr Ade", hours_ahead: int = 10) -> dict[str, str]:
    """A slot that has definitely not started yet, in the API's own Z-suffixed form."""
    start = (datetime.now(UTC) + timedelta(hours=hours_ahead)).replace(
        minute=0, second=0, microsecond=0
    )
    return {
        "id": slot_id,
        "provider": provider,
        "start": _iso_z(start + timedelta(minutes=30)),
        "end": _iso_z(start + timedelta(minutes=60)),
    }


def booking_body(slot_id: str, name: str, email: str) -> dict[str, str]:
    return {"slot_id": slot_id, "name": name, "email": email}


async def reset_slots(
    client: httpx.AsyncClient, headers: dict[str, str], *slots: dict[str, str]
) -> httpx.Response:
    return await client.post("/reset", json={"slots": list(slots)}, headers=headers)


async def test_slots_without_api_key_is_401(api_client: httpx.AsyncClient) -> None:
    response = await api_client.get("/slots")
    assert response.status_code == 401, response.text
    assert response.json() == {"error": "unauthorized"}


async def test_booking_with_wrong_api_key_is_401(api_client: httpx.AsyncClient) -> None:
    response = await api_client.post(
        "/bookings",
        json=booking_body("s1", "Ada Obi", "ada@example.com"),
        headers={"X-API-Key": "not-the-configured-key"},
    )
    assert response.status_code == 401, response.text
    assert response.json() == {"error": "unauthorized"}


async def test_malformed_json_body_is_400(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    response = await api_client.post(
        "/bookings",
        content=b'{"slot_id": "s1",',
        headers={**headers, "Content-Type": "application/json"},
    )
    assert response.status_code == 400, response.text
    assert response.json() == {"error": "invalid JSON body"}


async def test_reset_slot_missing_required_field_is_400(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    broken = future_slot("s1")
    del broken["end"]
    response = await api_client.post("/reset", json={"slots": [broken]}, headers=headers)
    assert response.status_code == 400, response.text
    assert response.json() == {"error": "each slot needs id, provider, start and end"}


async def test_booking_after_reset_is_201_and_marks_slot_taken(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    reset = await reset_slots(api_client, headers, future_slot("s1"))
    assert reset.status_code == 200, reset.text

    booked = await api_client.post(
        "/bookings", json=booking_body("s1", "Ada Obi", "ada@example.com"), headers=headers
    )
    assert booked.status_code == 201, booked.text
    body = booked.json()
    assert body["slot_id"] == "s1"
    assert body["name"] == "Ada Obi"
    assert body["email"] == "ada@example.com"
    assert body["status"] == "confirmed"
    assert body["id"]
    assert body["created_at"].endswith("Z")

    listed = await api_client.get("/slots", headers=headers)
    assert listed.status_code == 200, listed.text
    assert [slot["available"] for slot in listed.json()["slots"]] == [False]


async def test_booking_a_taken_slot_is_409(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    await reset_slots(api_client, headers, future_slot("s1"))
    first = await api_client.post(
        "/bookings", json=booking_body("s1", "Ada Obi", "ada@example.com"), headers=headers
    )
    assert first.status_code == 201, first.text

    second = await api_client.post(
        "/bookings", json=booking_body("s1", "Ben Cal", "ben@example.com"), headers=headers
    )
    assert second.status_code == 409, second.text
    assert second.json() == {"error": "slot already booked"}


async def test_unknown_booking_id_is_404(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    response = await api_client.get("/bookings/nope", headers=headers)
    assert response.status_code == 404, response.text
    assert response.json() == {"error": "booking not found"}
