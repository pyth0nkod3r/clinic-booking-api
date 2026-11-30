"""U4-1 (run 20261130-tdd-adoption): ASCII control characters are refused at the input boundary.

The U4 pre-release pass found a genuine 500: a NUL byte travels into asyncpg as a
bind parameter and Postgres answers CharacterNotInRepertoireError, which the app's
catch-all handler turns into {"error": "internal server error"}. `GET /slots?provider=%00`
reproduces it, and POST /bookings is exposed the same way because EMAIL_RE (`[^\\s@]+`)
admits NUL, so an email, a name or a slot_id reaches the INSERT untouched.

RED first (constitution section 1): every test asserts the boundary verdict - 400 plus the
app's own error envelope - and nothing else. On the unfixed app they fail on that verdict
(wrong status, or the app crashing instead of answering), never on an import, a fixture or
a missing dependency.

All assertions travel through the HTTP surface only; no test looks inside db.py or the
validation helpers.
"""

import json
from datetime import UTC, datetime, timedelta
from urllib.parse import quote

import httpx
import pytest

pytestmark = pytest.mark.asyncio(loop_scope="session")

NUL = "\x00"
X01 = "\x01"


def refused(field: str) -> dict[str, str]:
    """The exact body the API owes for a rejected string - one message per field."""
    return {"error": f"{field} must not contain control characters"}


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
        "start": _iso_z(start),
        "end": _iso_z(start + timedelta(minutes=30)),
    }


def booking_body(slot_id: str, name: str, email: str) -> dict[str, str]:
    return {"slot_id": slot_id, "name": name, "email": email}


async def reset_slots(
    client: httpx.AsyncClient, headers: dict[str, str], *slots: dict[str, str]
) -> httpx.Response:
    response = await client.post("/reset", json={"slots": list(slots)}, headers=headers)
    assert response.status_code == 200, response.text
    return response


async def call_api(
    client: httpx.AsyncClient, method: str, path: str, **kwargs: object
) -> httpx.Response:
    """One request, with a server-faithful answer for an app that crashes on it.

    The U4-1 defect surfaces in-process as an *exception*, not a status: Starlette's
    ServerErrorMiddleware sends the 500 and then re-raises so the real server can log it
    (verified against uvicorn in U5: `GET /slots?provider=%00` -> HTTP 500), while httpx's
    ASGITransport hands that re-raise straight back to the caller. At this boundary a crash
    and a 500 are the same defect, so the crash is recorded as the 500 uvicorn would have
    sent and the assertion in each test still owns the verdict. Once the boundary rejects
    the input this helper is never reached.
    """
    try:
        return await client.request(method, path, **kwargs)
    except Exception as exc:  # deliberate: any app crash is the 500 the server would send
        request = client.build_request(method, path, **kwargs)
        body = json.dumps({"error": "internal server error"}).encode()
        return httpx.Response(
            status_code=500,
            request=request,
            headers={"content-type": "application/json"},
            content=body,
            extensions={"reason": f"{type(exc).__name__}: {exc}"},
        )


# ---- query parameters ---------------------------------------------------------


async def test_slots_rejects_nul_in_provider_with_400(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    response = await call_api(
        api_client, "GET", "/slots", headers=headers, params={"provider": f"Dr{NUL}Ade"}
    )
    assert response.status_code == 400, f"{response.status_code} {response.text}"
    assert response.json() == refused("provider")


async def test_slots_rejects_other_control_char_in_provider_with_400(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    # 0x01 is legal Postgres text, so this one is wrong today as a 200 that happily
    # filters slots on junk - the boundary owes a 400 for the whole control range.
    response = await call_api(
        api_client, "GET", "/slots", headers=headers, params={"provider": f"Dr Ade{X01}"}
    )
    assert response.status_code == 400, f"{response.status_code} {response.text}"
    assert response.json() == refused("provider")


async def test_list_bookings_rejects_nul_in_email_with_400(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    response = await call_api(
        api_client, "GET", "/bookings", headers=headers, params={"email": f"ada{NUL}@example.com"}
    )
    assert response.status_code == 400, f"{response.status_code} {response.text}"
    assert response.json() == refused("email")


async def test_get_booking_rejects_nul_in_id_with_400(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    response = await call_api(
        api_client, "GET", f"/bookings/{quote(f'ada{NUL}b')}", headers=headers
    )
    assert response.status_code == 400, f"{response.status_code} {response.text}"
    assert response.json() == refused("booking id")


# ---- request bodies -----------------------------------------------------------


async def test_booking_rejects_nul_in_email_with_400(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    await reset_slots(api_client, headers, future_slot("s1"))
    response = await call_api(
        api_client,
        "POST",
        "/bookings",
        headers=headers,
        json=booking_body("s1", "Ada Obi", f"ada{NUL}@example.com"),
    )
    assert response.status_code == 400, f"{response.status_code} {response.text}"
    assert response.json() == refused("email")


async def test_booking_rejects_nul_in_name_with_400(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    await reset_slots(api_client, headers, future_slot("s1"))
    response = await call_api(
        api_client,
        "POST",
        "/bookings",
        headers=headers,
        json=booking_body("s1", f"Ada{NUL}Obi", "ada@example.com"),
    )
    assert response.status_code == 400, f"{response.status_code} {response.text}"
    assert response.json() == refused("name")


async def test_booking_rejects_nul_in_slot_id_with_400(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    await reset_slots(api_client, headers, future_slot("s1"))
    response = await call_api(
        api_client,
        "POST",
        "/bookings",
        headers=headers,
        json=booking_body(f"s{NUL}1", "Ada Obi", "ada@example.com"),
    )
    assert response.status_code == 400, f"{response.status_code} {response.text}"
    assert response.json() == refused("slot_id")


async def test_reset_rejects_nul_in_provider_with_400(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    response = await call_api(
        api_client,
        "POST",
        "/reset",
        headers=headers,
        json={"slots": [future_slot("s1", provider=f"Dr{NUL}Ade")]},
    )
    assert response.status_code == 400, f"{response.status_code} {response.text}"
    assert response.json() == refused("provider")


# ---- the guard must not become a blanket rejection ----------------------------


async def test_legitimate_non_ascii_values_still_book(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    """Control characters are junk; real accented text is not. The guard owes both."""
    await reset_slots(api_client, headers, future_slot("s1", provider="Dr Adé"))
    response = await call_api(
        api_client,
        "POST",
        "/bookings",
        headers=headers,
        json=booking_body("s1", "Kölle Adé", "ada.obi@example.com"),
    )
    assert response.status_code == 201, f"{response.status_code} {response.text}"
    body = response.json()
    assert body["name"] == "Kölle Adé"
    assert body["email"] == "ada.obi@example.com"
    assert body["status"] == "confirmed"


# ---- paging parameters (U5-FIX finding 3) --------------------------------------


async def test_list_bookings_refuses_non_ascii_digit_limit_with_400(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    """The strict parse the exemption leaned on was not strict.

    `isdigit()` is Unicode-aware, so the superscript two passes it and then raises ValueError
    inside int(). Until the boundary rule covered `limit`, that ValueError reached the catch-all
    handler, i.e. a paging parameter could produce a 500 - the defect class U4-1 retired, hiding on
    a query parameter because the route reads the query by hand and the generated OpenAPI therefore
    documents no `limit` parameter for a fuzzer to attack.
    """
    response = await call_api(
        api_client,
        "GET",
        "/bookings",
        headers=headers,
        params={"email": "ada@example.com", "limit": "\u00b2"},
    )
    assert response.status_code == 400, f"{response.status_code} {response.text}"
    assert response.json() == {"error": "limit must be an integer between 1 and 50"}


async def test_list_bookings_refuses_control_character_in_cursor_with_400(
    api_client: httpx.AsyncClient, headers: dict[str, str]
) -> None:
    """`cursor` is screened by the same rule as every other request string, not by luck."""
    response = await call_api(
        api_client,
        "GET",
        "/bookings",
        headers=headers,
        params={"email": "ada@example.com", "cursor": f"eyJ0{NUL}iIn0"},
    )
    assert response.status_code == 400, f"{response.status_code} {response.text}"
    assert response.json() == refused("cursor")
