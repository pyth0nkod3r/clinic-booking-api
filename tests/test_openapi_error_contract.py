"""U4-2 (run 20261130-tdd-adoption): the generated OpenAPI must document the errors the app sends.

U4's contract fuzzing reported every legitimate 4xx as an undocumented status code (ST103)
because the generated document carries 200 plus FastAPI's automatic 422 and nothing else:
no components/responses, no per-route error entry, so the docs site renders no error
contract at all. FastAPI also documents that 422 with its own HTTPValidationError envelope -
{"detail": [...]} - which this API never sends: server.py answers every validation error as
400 {"error": "invalid request"}.

These tests read app.openapi() only - the document the docs site and Schemathesis consume -
and state the contract independently of how api/ chooses to build it. 403 and 412 are
deliberately absent: no route in this app can produce them.
"""

import json
from pathlib import Path
from typing import Any

from server import app

# The envelope the API actually sends, restated here rather than imported, so a change to
# api/ cannot quietly move the goalposts (constitution section 4).
EXPECTED_ENVELOPE_KEYS = {"error"}

# One shared component per status code the app genuinely returns.
EXPECTED_COMPONENTS = {
    "BadRequest",
    "Unauthorized",
    "NotFound",
    "Conflict",
    "UnprocessableEntity",
    "TooManyRequests",
}

# method + path -> every status the operation really answers with, success included.
DOCUMENTED_RESPONSES: dict[tuple[str, str], set[str]] = {
    ("GET", "/"): {"200"},
    ("POST", "/reset"): {"200", "400", "401"},
    ("GET", "/slots"): {"200", "400", "401"},
    ("POST", "/bookings"): {"201", "400", "401", "404", "409", "422", "429"},
    ("GET", "/bookings"): {"200", "400", "401"},
    ("GET", "/bookings/{booking_id}"): {"200", "400", "401", "404"},
    ("DELETE", "/bookings/{booking_id}"): {"200", "400", "401", "404", "409"},
}

ERROR_CODES = {"400", "401", "404", "409", "422", "429"}


def _document() -> dict[str, Any]:
    return app.openapi()


def _resolve(document: dict[str, Any], ref: str) -> Any:
    """Follow a local '#/a/b/c' reference, or report that it does not resolve."""
    if not ref.startswith("#/"):
        return None
    node: Any = document
    for part in ref.removeprefix("#/").split("/"):
        if not isinstance(node, dict) or part not in node:
            return None
        node = node[part]
    return node


def _operations(document: dict[str, Any]) -> list[tuple[str, str, dict[str, Any]]]:
    found: list[tuple[str, str, dict[str, Any]]] = []
    for path, item in document.get("paths", {}).items():
        if not isinstance(item, dict):
            continue
        for method, operation in item.items():
            if isinstance(operation, dict) and method in {"get", "post", "put", "patch", "delete"}:
                found.append((method.upper(), path, operation))
    return found


def _json_schema_of(response: Any) -> Any:
    if not isinstance(response, dict):
        return None
    content = response.get("content", {})
    if not isinstance(content, dict):
        return None
    media = content.get("application/json")
    if not isinstance(media, dict):
        return None
    return media.get("schema")


def test_error_responses_are_defined_once_in_components() -> None:
    components = _document().get("components", {})
    shared = components.get("responses")
    assert isinstance(shared, dict), (
        f"components.responses is missing entirely: {components.keys()}"
    )
    assert set(shared) == EXPECTED_COMPONENTS


def test_every_operation_documents_exactly_the_statuses_it_returns() -> None:
    document = _document()
    seen: set[tuple[str, str]] = set()
    for method, path, operation in _operations(document):
        seen.add((method, path))
        expected = DOCUMENTED_RESPONSES[(method, path)]
        documented = set(operation.get("responses", {}))
        missing = expected - documented
        never_returned = documented - expected
        assert not missing and not never_returned, (
            f"{method} {path} documents {sorted(documented)}: "
            f"missing {sorted(missing)}, never returned {sorted(never_returned)}"
        )
    assert seen == set(DOCUMENTED_RESPONSES), f"operations moved: {sorted(seen)}"


def test_documented_error_responses_use_the_real_envelope() -> None:
    document = _document()
    for method, path, operation in _operations(document):
        for code in DOCUMENTED_RESPONSES[(method, path)] & ERROR_CODES:
            entry = operation.get("responses", {}).get(code)
            assert isinstance(entry, dict), f"{method} {path} {code} has no response object"
            assert "$ref" in entry, f"{method} {path} {code} is not a shared component: {entry}"
            resolved = _resolve(document, entry["$ref"])
            assert isinstance(resolved, dict), (
                f"{method} {path} {code} -> {entry['$ref']} does not resolve"
            )
            assert resolved.get("description"), (
                f"{method} {path} {code} component has no description"
            )
            schema = _json_schema_of(resolved)
            assert isinstance(schema, dict), (
                f"{method} {path} {code} component documents no JSON body"
            )
            assert schema.get("type") == "object", (
                f"{method} {path} {code} is not an object: {schema}"
            )
            assert set(schema.get("required", [])) == EXPECTED_ENVELOPE_KEYS
            properties = schema.get("properties", {})
            assert set(properties) == EXPECTED_ENVELOPE_KEYS
            assert properties["error"].get("type") == "string"


def test_fastapis_validation_envelope_is_not_documented() -> None:
    """This app never answers with FastAPI's {"detail": [...]} shape."""
    document = _document()
    schemas = document.get("components", {}).get("schemas", {})
    assert "HTTPValidationError" not in schemas, (
        f"FastAPI's validation model is still published: {sorted(schemas)}"
    )
    for method, path, operation in _operations(document):
        for code, entry in operation.get("responses", {}).items():
            if isinstance(entry, dict) and isinstance(entry.get("$ref"), str):
                assert "HTTPValidationError" not in entry["$ref"], (
                    f"{method} {path} {code} -> {entry['$ref']}"
                )
            schema = _json_schema_of(entry)
            if isinstance(schema, dict):
                assert "detail" not in schema.get("properties", {}), (
                    f"{method} {path} {code} documents {'detail'}"
                )


def test_every_component_is_used_and_every_reference_resolves() -> None:
    document = _document()
    refs: list[str] = []

    def walk(node: Any) -> None:
        if isinstance(node, dict):
            for key, value in node.items():
                if key == "$ref" and isinstance(value, str):
                    refs.append(value)
                else:
                    walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)

    walk(document)
    unresolved = [ref for ref in refs if _resolve(document, ref) is None]
    assert not unresolved, f"dangling references: {sorted(set(unresolved))}"

    referenced_names = {ref.removeprefix("#/components/responses/") for ref in refs}
    shared = set(document.get("components", {}).get("responses", {}))
    unused = shared - referenced_names
    assert not unused, f"error components no route references: {sorted(unused)}"


# --- U5-FIX finding 1 (run 20261130-tdd-adoption): docs/openapi.json is generated, not
# hand-maintained. docs/index.html renders this committed file while the app answers
# /openapi.json with its own document; U5's review caught the committed copy drifted -
# components/responses empty, no 401 on any operation, 422-era entries, refs with nothing
# behind them. scripts/gen-openapi.py now writes the file from app.openapi() plus the
# hand-authored layer in scripts/openapi-extensions.json, and these tests are the drift gate:
# the file on disk must carry the same error contract as the app that serves it.

DOCS_FILE = Path(__file__).resolve().parents[1] / "docs" / "openapi.json"

# The body each success response documents, restated here so the gate is independent of the
# generator that writes it (constitution section 4).
EXPECTED_BODY_REFS: dict[tuple[str, str, str], str] = {
    ("POST", "/bookings", "201"): "#/components/schemas/Booking",
    ("GET", "/bookings/{booking_id}", "200"): "#/components/schemas/Booking",
    ("DELETE", "/bookings/{booking_id}", "200"): "#/components/schemas/Booking",
}


def _docs_document() -> dict[str, Any]:
    assert DOCS_FILE.is_file(), f"{DOCS_FILE} is missing"
    return json.loads(DOCS_FILE.read_text(encoding="utf-8"))


def _collect_refs(node: Any, found: list[str]) -> None:
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "$ref" and isinstance(value, str):
                found.append(value)
            else:
                _collect_refs(value, found)
    elif isinstance(node, list):
        for value in node:
            _collect_refs(value, found)


def test_docs_file_publishes_the_same_error_components_as_the_app() -> None:
    committed = _docs_document().get("components", {}).get("responses")
    generated = _document().get("components", {}).get("responses")
    assert generated is not None, "the app documents no components.responses to compare against"
    assert committed == generated, (
        "docs/openapi.json components.responses drifted from app.openapi(): "
        f"{sorted(committed or {})} vs {sorted(generated)}"
    )
    assert set(committed or {}) == EXPECTED_COMPONENTS


def test_docs_file_documents_exactly_the_statuses_the_app_documents() -> None:
    document = _docs_document()
    seen: set[tuple[str, str]] = set()
    for method, path, operation in _operations(document):
        seen.add((method, path))
        expected = DOCUMENTED_RESPONSES[(method, path)]
        documented = set(operation.get("responses", {}))
        missing = expected - documented
        stale = documented - expected
        assert not missing and not stale, (
            f"{method} {path} in docs/openapi.json documents {sorted(documented)}: "
            f"missing {sorted(missing)}, no longer returned {sorted(stale)}"
        )
    assert seen == set(DOCUMENTED_RESPONSES), (
        f"operations moved in docs/openapi.json: {sorted(seen)}"
    )


def test_every_reference_in_the_docs_file_resolves() -> None:
    document = _docs_document()
    refs: list[str] = []
    _collect_refs(document, refs)
    assert refs, "docs/openapi.json carries no reference at all"
    unresolved = [ref for ref in refs if _resolve(document, ref) is None]
    assert not unresolved, f"dangling references in docs/openapi.json: {sorted(set(unresolved))}"
    validation_era = [ref for ref in refs if "HTTPValidationError" in ref]
    assert not validation_era, (
        f"FastAPI-era entries survived in docs/openapi.json: {validation_era}"
    )


def test_docs_file_keeps_the_hand_authored_security_and_body_examples() -> None:
    """The generated document carries no request bodies, response schemas or security."""
    document = _docs_document()
    schemes = document.get("components", {}).get("securitySchemes", {})
    assert "apiKey" in schemes, (
        f"docs/openapi.json lost the hand-authored securityScheme: {schemes}"
    )
    assert schemes["apiKey"].get("name") == "X-API-Key"
    assert schemes["apiKey"].get("in") == "header"
    assert {"apiKey": []} in document.get("security", []), (
        "docs/openapi.json no longer requires X-API-Key"
    )
    for (method, path, code), ref in EXPECTED_BODY_REFS.items():
        operation = document.get("paths", {}).get(path, {}).get(method.lower())
        assert isinstance(operation, dict), f"docs/openapi.json lost {method} {path}"
        schema = _json_schema_of(operation.get("responses", {}).get(code))
        assert isinstance(schema, dict) and schema.get("$ref") == ref, (
            f"{method} {path} {code} does not document {ref}: {schema}"
        )
    page = _json_schema_of(document["paths"]["/bookings"]["get"]["responses"].get("200"))
    items = (page or {}).get("properties", {}).get("bookings", {}).get("items", {})
    assert items.get("$ref") == "#/components/schemas/Booking", (
        f"GET /bookings 200 does not document a list of Booking: {page}"
    )
