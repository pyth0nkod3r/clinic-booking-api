"""Direct unit tests for the U4 mutation sample (pre-release assurance only).

Filename deliberately does NOT match test_*.py, so the repo suite can never collect
it: scripts/release-check.sh copies it into the gitignored .release-mutmut/tests/
tree as test_booking_pure.py, where it drives the mutation run.

The sample module is a verbatim extraction of the pure functions in api/server.py.
Every assertion mirrors a contract the repo suite already depends on end-to-end
(cursor pagination in tests/test_booking_flows.py, the X-API-Key comparison behind
the 401s in tests/test_bookings_api.py, the {"error": ...} shape), but asserts it on
the functions themselves so a mutant is killed without a database round-trip.
No repo test is read, changed or duplicated by the release pass.
"""

from datetime import UTC, datetime

import pytest
from sample.booking_pure import (
    ApiError,
    clean_str,
    constant_time_eq,
    decode_cursor,
    encode_cursor,
    iso,
    row_to_booking,
    row_to_slot,
    sha256,
)
from sample.textguard_pure import control_char_in


def test_iso_formats_utc_as_zulu_with_microseconds() -> None:
    dt = datetime(2026, 11, 30, 12, 30, 45, 123456, tzinfo=UTC)
    assert iso(dt) == "2026-11-30T12:30:45.123456Z"
    assert iso(datetime(2026, 1, 1, 0, 0, 0, 1, tzinfo=UTC)) < iso(
        datetime(2026, 1, 1, 0, 0, 0, 2, tzinfo=UTC)
    )


def test_sha256_matches_known_digests_and_is_stable() -> None:
    assert sha256("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    assert len(sha256("")) == 64
    assert sha256("a") != sha256("b")
    assert sha256("a") == sha256("a")


def test_constant_time_eq_accepts_only_the_exact_key() -> None:
    assert constant_time_eq("u4-release-scratch-key", "u4-release-scratch-key") is True
    assert constant_time_eq("", "") is True
    assert constant_time_eq("key", "keys") is False
    assert constant_time_eq("Key", "key") is False
    assert constant_time_eq("u4-release-scratch-ke", "u4-release-scratch-key") is False


def test_clean_str_trims_strings_stringifies_numbers_and_rejects_the_rest() -> None:
    assert clean_str("  Bob@X.io  ") == "Bob@X.io"
    assert clean_str(" \t\n") == ""
    assert clean_str("") == ""
    assert clean_str(7) == "7"
    assert clean_str(7.5) == "7.5"
    assert clean_str(0) == "0"
    assert clean_str(None) == ""
    assert clean_str(["a"]) == ""
    # bool is an int in Python, so True stringifies rather than being dropped.
    assert clean_str(True) == "True"


def test_cursor_round_trips_timestamp_and_id() -> None:
    dt = datetime(2026, 11, 30, 9, 15, 0, 654321, tzinfo=UTC)
    cursor = encode_cursor(dt, "bk-0f9c")
    assert cursor == encode_cursor(dt, "bk-0f9c")
    back_at, back_id = decode_cursor(cursor)
    assert back_at == dt
    assert back_id == "bk-0f9c"


# Wire format pinned, so a change in base64 or padding handling is caught at the
# byte level and not only through a round trip that can hide it.
GOLDEN_CURSOR = "eyJ0IjogIjIwMjYtMTEtMzBUMDk6MTU6MDAuNjU0MzIxWiIsICJpIjogInMxIn0"


def test_encode_cursor_golden_wire_format() -> None:
    dt = datetime(2026, 11, 30, 9, 15, 0, 654321, tzinfo=UTC)
    assert encode_cursor(dt, "s1") == GOLDEN_CURSOR
    # The unpadded tail is what the API puts in next_cursor.
    assert len(GOLDEN_CURSOR) % 4 == 3


def test_decode_cursor_golden_wire_format() -> None:
    at, booking_id = decode_cursor(GOLDEN_CURSOR)
    assert at == datetime(2026, 11, 30, 9, 15, 0, 654321, tzinfo=UTC)
    assert booking_id == "s1"


def test_cursor_round_trips_every_padding_remainder() -> None:
    dt = datetime(2026, 11, 30, 9, 15, 0, 654321, tzinfo=UTC)
    remainders = set()
    for booking_id in ("s1", "bk-0f9c", "x"):
        cursor = encode_cursor(dt, booking_id)
        remainders.add(len(cursor) % 4)
        assert decode_cursor(cursor) == (dt, booking_id)
    # At least one sample must need 1 pad character and one 3, otherwise the
    # padding arithmetic below len(cursor) % 4 is never exercised.
    assert remainders & {1, 3}


def test_cursor_is_url_safe_unpadded_json() -> None:
    cursor = encode_cursor(datetime(2026, 11, 30, tzinfo=UTC), "0f9c")
    assert "=" not in cursor
    assert "+" not in cursor
    assert "/" not in cursor
    decode_cursor(cursor)  # the unpadded form is what the API sends back


def test_decode_cursor_rejects_garbage_with_400_invalid_cursor() -> None:
    for bad in ("not-a-cursor", "", "AAAA", "eyJ0IjogIm5vIn0"):
        with pytest.raises(ApiError) as exc:
            decode_cursor(bad)
        assert exc.value.status == 400
        assert exc.value.message == "invalid cursor"


def test_decode_cursor_rejects_naive_timestamps() -> None:
    import base64
    import json

    naive = (
        base64.urlsafe_b64encode(json.dumps({"t": "2026-11-30T09:15:00", "i": "x"}).encode())
        .decode()
        .rstrip("=")
    )
    with pytest.raises(ApiError) as exc:
        decode_cursor(naive)
    assert exc.value.status == 400


def test_row_to_booking_serialises_every_field_with_iso_timestamp() -> None:
    row = {
        "id": "bk1",
        "slot_id": "s1",
        "name": "Ada",
        "email": "ada@x.io",
        "status": "confirmed",
        "created_at": datetime(2026, 11, 30, 10, 0, 0, 500000, tzinfo=UTC),
    }
    assert row_to_booking(row) == {
        "id": "bk1",
        "slot_id": "s1",
        "name": "Ada",
        "email": "ada@x.io",
        "status": "confirmed",
        "created_at": "2026-11-30T10:00:00.500000Z",
    }


def test_row_to_slot_adds_available_only_when_asked_and_present() -> None:
    row = {
        "id": "s1",
        "provider": "mckey",
        "start": datetime(2026, 12, 1, tzinfo=UTC),
        "end": datetime(2026, 12, 1, 1, tzinfo=UTC),
    }
    plain = row_to_slot(row)
    assert plain == {
        "id": "s1",
        "provider": "mckey",
        "start": "2026-12-01T00:00:00Z",
        "end": "2026-12-01T01:00:00Z",
    }
    assert "available" not in plain
    assert "available" not in row_to_slot(row, with_available=True)
    out = row_to_slot(dict(row, available=True), with_available=True)
    assert out["available"] is True
    assert row_to_slot(dict(row, available=False), with_available=True)["available"] is False


def test_row_to_slot_default_keeps_available_out_even_when_the_row_has_it() -> None:
    # GET /slots calls row_to_slot(row) with the default. A row straight from the
    # availability query does carry "available", and it must not leak into the
    # level 1 response shape.
    row = {
        "id": "s2",
        "provider": "nghealth",
        "start": datetime(2026, 12, 2, tzinfo=UTC),
        "end": datetime(2026, 12, 2, 1, tzinfo=UTC),
        "available": True,
    }
    assert "available" not in row_to_slot(row)
    assert "available" not in row_to_slot(row, with_available=False)
    assert row_to_slot(row, with_available=True)["available"] is True


def test_api_error_carries_status_and_message() -> None:
    err = ApiError(409, "slot already booked")
    assert err.status == 409
    assert err.message == "slot already booked"
    assert isinstance(err, Exception)


# ---- U5-FIX finding 5: the boundary detector is sampled too ----------------------
#
# control_char_in (api/textguard.py) decides which request strings the API refuses, and no
# mutant of it had ever been judged: the sample extracted api/server.py only. These assertions
# mirror what tests/test_control_chars.py depends on end-to-end - the whole C0 range plus DEL
# refused, ordinary and non-ASCII text accepted - asserted on the detector itself, so a mutant
# is killed without a database round-trip.


def test_control_char_in_finds_every_c0_control_and_del() -> None:
    for code in list(range(0x00, 0x20)) + [0x7F]:
        assert control_char_in(f"a{chr(code)}b") == chr(code), hex(code)


def test_control_char_in_accepts_the_text_the_booking_contract_needs() -> None:
    for value in (
        "",
        "Ada Obi",
        "ada@example.com",
        "Kölle Adé",
        "slot-2026-11-30",
        "\u0080",
        "\u2028",
    ):
        assert control_char_in(value) is None, repr(value)


def test_control_char_in_reports_the_first_control_character_only() -> None:
    assert control_char_in("\x01\x02") == "\x01"
    assert control_char_in("a\x00b\x1fc") == "\x00"
