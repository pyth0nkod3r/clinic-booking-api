"""ASCII control-character detection for request text (U4-1, run 20261130-tdd-adoption).

Every string a request carries into this API reaches Postgres as a bind parameter. Postgres
refuses NUL (0x00) inside a text value with CharacterNotInRepertoireError, and until U4-1
nothing checked: `GET /slots?provider=%00` and a booking whose email, name or slot_id held a
NUL all produced a genuine 500, the catch-all handler hiding the database error. Other ASCII
control characters do get stored - a 0x01 filtered a slot list happily - which is junk the
booking contract has no meaning for.

The boundary rule is one line: a string containing an ASCII control character (C0 0x00-0x1F,
including tab and newline, plus 0x7F) is not accepted, whatever the field. Non-ASCII text -
accented names, unicode domains - is unaffected, because Postgres stores it and patients type
it.

This module is deliberately HTTP-agnostic and dependency-free: it only answers "is this
character legal in request text". The status code and the error envelope are the app's
decision (api/server.py raises its own ApiError with CONTROL_CHARS_REASON), which keeps the
detection reusable and keeps it out of every route's way.

CONSTITUTION section 7 makes this the standing rule for new fields too: any string a route
reads is filtered before it is bound.
"""

import re

# C0 controls (0x00-0x1F) and DEL. ASCII-only on purpose: U+0080-U+009F are stored by
# Postgres without complaint and carry no meaning for a booking field either way.
CONTROL_CHARS_RE = re.compile(r"[\x00-\x1f\x7f]")

# The wording every rejection of this kind shares, so the boundary reads the same in
# every response and every test.
CONTROL_CHARS_REASON = "must not contain control characters"


def control_char_in(value: str) -> str | None:
    """The first ASCII control character in value, or None when the string is acceptable.

    Callers report the field, never the character: echoing control bytes back into a
    response body is a gift to whoever sent them.
    """
    match = CONTROL_CHARS_RE.search(value)
    return match.group(0) if match is not None else None
