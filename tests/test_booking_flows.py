"""Level 3-5 boundary behaviours completing the e2e port (U2, run 20261130-tdd-adoption).

Companion to test_bookings_api.py (the U2a core): these are the remaining
behaviours listed for the U2 port - slot-reset replacement, unknown slot, started
slot, idempotency replay + key clash, cursor pagination, cancellation, the
concurrency race, and the rolling rate limit.

Characterisation tests (U1 finding F6): the behaviour already exists; these lock
it. A failing assertion is a genuine RED for the critic, never a test to soften.
HTTP surface only; one behaviour per test (gate 1).
"""

import asyncio
import uuid
from datetime import UTC, datetime, timedelta

import httpx
import pytest
from test_bookings_api import booking_body, future_slot, reset_slots

pytestmark = pytest.mark.asyncio(loop_scope="session")


def _past_slot(slot_id: str) -> dict[str, str]:
    start = (datetime.now(UTC) - timedelta(hours=2)).replace(minute=0, second=0, microsecond=0)
    return {
        "id": slot_id,
        "provider": "Dr Late",
        "start": start.isoformat().replace("+00:00", "Z"),
        "end": (start + timedelta(minutes=30)).isoformat().replace("+00:00", "Z"),
    }


async def test_reset_replaces_previous_slots_and_clears_bookings(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    await reset_slots(api_client, headers, future_slot("a1"), future_slot("a2"))
    book = await api_client.post(
        "/bookings", json=booking_body("a1", "Ada Obi", "ada@example.com"), headers=headers
    )
    assert book.status_code == 201, book.text

    replaced = await reset_slots(api_client, headers, future_slot("b1", "Dr Bello"))
    assert replaced.status_code == 200, replaced.text

    slots = (await api_client.get("/slots", headers=headers)).json()["slots"]
    assert [s["id"] for s in slots] == ["b1"]
    after = await api_client.get("/bookings", params={"email": "ada@example.com"}, headers=headers)
    assert after.status_code == 200, after.text
    assert after.json()["bookings"] == []


async def test_booking_unknown_slot_returns_404(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    response = await api_client.post(
        "/bookings", json=booking_body("ghost-slot", "Ada Obi", "ada@example.com"), headers=headers
    )
    assert response.status_code == 404, response.text
    assert response.json() == {"error": "slot not found"}


async def test_booking_started_slot_returns_400(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    await reset_slots(api_client, headers, _past_slot("late1"))
    response = await api_client.post(
        "/bookings", json=booking_body("late1", "Ada Obi", "ada@example.com"), headers=headers
    )
    assert response.status_code == 400, response.text
    assert response.json() == {"error": "slot has already started"}


async def test_idempotency_replay_returns_the_same_response(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    await reset_slots(api_client, headers, future_slot("i1"))
    body = booking_body("i1", "Ida Obi", "ida@example.com")
    first = await api_client.post(
        "/bookings", json=body, headers={**headers, "Idempotency-Key": "idem-1"}
    )
    assert first.status_code == 201, first.text
    replay = await api_client.post(
        "/bookings", json=body, headers={**headers, "Idempotency-Key": "idem-1"}
    )
    assert replay.status_code == 201, replay.text
    assert replay.json() == first.json()
    listed = await api_client.get("/bookings", params={"email": "ida@example.com"}, headers=headers)
    assert len(listed.json()["bookings"]) == 1


async def test_idempotency_key_with_different_body_returns_422(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    await reset_slots(api_client, headers, future_slot("i2"))
    first = await api_client.post(
        "/bookings",
        json=booking_body("i2", "Ida Obi", "ida@example.com"),
        headers={**headers, "Idempotency-Key": "idem-2"},
    )
    assert first.status_code == 201, first.text
    clash = await api_client.post(
        "/bookings",
        json=booking_body("i2", "Different Name", "ida@example.com"),
        headers={**headers, "Idempotency-Key": "idem-2"},
    )
    assert clash.status_code == 422, clash.text
    assert "error" in clash.json()


async def test_cursor_pagination_walks_all_pages(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    await reset_slots(api_client, headers, future_slot("p1"), future_slot("p2"), future_slot("p3"))
    booked_ids = set()
    for i in range(3):
        r = await api_client.post(
            "/bookings",
            json=booking_body(f"p{i + 1}", f"P{i + 1}", "pager@example.com"),
            headers=headers,
        )
        assert r.status_code == 201, r.text
        booked_ids.add(r.json()["id"])

    page1 = await api_client.get(
        "/bookings", params={"email": "pager@example.com", "limit": 2}, headers=headers
    )
    assert page1.status_code == 200, page1.text
    assert len(page1.json()["bookings"]) == 2
    cursor = page1.json()["next_cursor"]
    assert cursor is not None

    page2 = await api_client.get(
        "/bookings",
        params={"email": "pager@example.com", "limit": 2, "cursor": cursor},
        headers=headers,
    )
    assert page2.status_code == 200, page2.text
    assert len(page2.json()["bookings"]) == 1
    assert page2.json()["next_cursor"] is None

    seen = {b["id"] for b in page1.json()["bookings"]} | {b["id"] for b in page2.json()["bookings"]}
    assert seen == booked_ids


async def test_delete_booking_cancels_it(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    await reset_slots(api_client, headers, future_slot("c1"))
    book = await api_client.post(
        "/bookings", json=booking_body("c1", "Cal Obi", "cal@example.com"), headers=headers
    )
    assert book.status_code == 201, book.text
    response = await api_client.delete(f"/bookings/{book.json()['id']}", headers=headers)
    assert response.status_code == 200, response.text
    assert response.json()["status"] == "cancelled"


async def test_cancel_twice_returns_409(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    await reset_slots(api_client, headers, future_slot("c2"))
    book = await api_client.post(
        "/bookings", json=booking_body("c2", "Cal Obi", "cal@example.com"), headers=headers
    )
    assert book.status_code == 201, book.text
    first = await api_client.delete(f"/bookings/{book.json()['id']}", headers=headers)
    assert first.status_code == 200, first.text
    second = await api_client.delete(f"/bookings/{book.json()['id']}", headers=headers)
    assert second.status_code == 409, second.text
    assert second.json() == {"error": "booking already cancelled"}


async def test_delete_unknown_booking_returns_404(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    response = await api_client.delete(f"/bookings/{uuid.uuid4()}", headers=headers)
    assert response.status_code == 404, response.text
    assert response.json() == {"error": "booking not found"}


async def test_concurrent_bookings_of_one_slot_have_one_winner(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    await reset_slots(api_client, headers, future_slot("race"))
    responses = await asyncio.gather(
        *(
            api_client.post(
                "/bookings",
                json=booking_body("race", f"R{i}", f"r{i}@example.com"),
                headers=headers,
            )
            for i in range(6)
        )
    )
    codes = [r.status_code for r in responses]
    assert codes.count(201) == 1, codes
    assert codes.count(409) == 5, codes


async def test_rate_limit_blocks_sixth_attempt_with_retry_after(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    await reset_slots(api_client, headers, *(future_slot(f"rl{i}") for i in range(6)))
    for i in range(5):
        r = await api_client.post(
            "/bookings",
            json=booking_body(f"rl{i}", "Sam Gate", "gate@example.com"),
            headers=headers,
        )
        assert r.status_code == 201, r.text
    blocked = await api_client.post(
        "/bookings", json=booking_body("rl5", "Sam Gate", "gate@example.com"), headers=headers
    )
    assert blocked.status_code == 429, blocked.text
    retry_after = blocked.headers.get("retry-after")
    assert retry_after is not None and retry_after.isdigit() and 1 <= int(retry_after) <= 60
    other = await api_client.post(
        "/bookings", json=booking_body("rl5", "Fine Obi", "fine@example.com"), headers=headers
    )
    assert other.status_code == 201, other.text
