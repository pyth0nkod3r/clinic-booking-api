"""The booking API's error contract, kept in one place (U4-2, run 20261130-tdd-adoption).

Three related things live here and nothing else does:

* ENVELOPE_SCHEMA - the {"error": "<message>"} body every error gets, written once as JSON
  Schema. It describes what api/server.py's @app.exception_handler(ApiError) actually sends;
  the ApiError exception itself stays there, beside its handler and the pure-function sample
  scripts/release-check.sh extracts from that file.
* One shared OpenAPI response component for every status code the app actually answers with,
  referenced by each route's `responses=` argument through error_responses().
* BookingAPI - a FastAPI subclass that publishes those components. FastAPI copies each
  route's `responses` into the operation but never builds components/responses of its own.
  With nothing documented but the happy path, every legitimate 4xx reads as an undocumented
  status code (U4 finding U4-2, ST103), and a {"$ref": "#/components/responses/X"} with no
  components behind it would dangle. The subclass also corrects FastAPI's automatic 422
  entry, which documents an envelope this app never sends.

Contract scope: 403 and 412 are deliberately absent because no route in this app can
produce them; 500 is deliberately absent because it is a defect, not a contract - a 500
after U4-1 means an input slipped through the boundary, and Schemathesis flags it either
way. Documenting only the codes the app really returns is CONSTITUTION section 7.

This module changes how the contract is *described*. No request is answered differently.
"""

from typing import Any

from fastapi import FastAPI
from fastapi.openapi.utils import get_openapi

# The one error body this API sends, for every error, at every level.
ENVELOPE_SCHEMA: dict[str, Any] = {
    "type": "object",
    "required": ["error"],
    "properties": {
        "error": {
            "type": "string",
            "description": "Human-readable reason for the rejection.",
        }
    },
}

RETRY_AFTER_HEADER: dict[str, Any] = {
    "Retry-After": {
        "description": "Whole seconds until a new attempt for this email is accepted.",
        "schema": {"type": "integer", "minimum": 1},
    }
}


def _shared_response(description: str, headers: dict[str, Any] | None = None) -> dict[str, Any]:
    response: dict[str, Any] = {
        "description": description,
        "content": {"application/json": {"schema": ENVELOPE_SCHEMA}},
    }
    if headers is not None:
        response["headers"] = headers
    return response


# component name -> what it means in this API. The names are what the routes reference.
SHARED_RESPONSES: dict[str, dict[str, Any]] = {
    "BadRequest": _shared_response(
        "Malformed body or query, a missing or invalid field, a slot that has already "
        "started, a value containing control characters, or a bad cursor. Level 2."
    ),
    "Unauthorized": _shared_response("Missing or wrong X-API-Key. Level 2."),
    "NotFound": _shared_response("The referenced booking or slot does not exist. Levels 1 and 4."),
    "Conflict": _shared_response(
        "The request contradicts the current state: the slot already has a confirmed "
        "booking (level 3), or the booking is already cancelled. Level 3."
    ),
    "UnprocessableEntity": _shared_response(
        "An Idempotency-Key was replayed with a different body. Level 4."
    ),
    "TooManyRequests": _shared_response(
        "More than 5 booking attempts for this email within a rolling 60 seconds; the "
        "attempt is not counted. Level 5.",
        headers=RETRY_AFTER_HEADER,
    ),
}

# OpenAPI status code -> component name. Kept as a mapping so a route can only reference a
# component this module documents.
RESPONSE_COMPONENT_BY_CODE: dict[str, str] = {
    "400": "BadRequest",
    "401": "Unauthorized",
    "404": "NotFound",
    "409": "Conflict",
    "422": "UnprocessableEntity",
    "429": "TooManyRequests",
}


def error_responses(*codes: str) -> dict[int | str, dict[str, Any]]:
    """The `responses=` argument for a route: shared components, referenced, never copied.

    A code this module has no component for is a programming error, raised here rather
    than silently producing a dangling reference in the published document.
    """
    missing = [code for code in codes if code not in RESPONSE_COMPONENT_BY_CODE]
    if missing:
        raise KeyError(f"no documented error component for {sorted(missing)}")
    responses: dict[int | str, dict[str, Any]] = {}
    for code in codes:
        responses[code] = {"$ref": f"#/components/responses/{RESPONSE_COMPONENT_BY_CODE[code]}"}
    return responses


def _refs_in(node: Any) -> list[str]:
    found: list[str] = []
    stack: list[Any] = [node]
    while stack:
        current = stack.pop()
        if isinstance(current, dict):
            for key, value in current.items():
                if key == "$ref" and isinstance(value, str):
                    found.append(value)
                else:
                    stack.append(value)
        elif isinstance(current, list):
            stack.extend(current)
    return found


SCHEMA_REF_PREFIX = "#/components/schemas/"


def _drop_fastapi_validation_defaults(document: dict[str, Any]) -> None:
    """Remove FastAPI's automatic 422 documentation from every operation.

    FastAPI documents 422 with its HTTPValidationError model on any route that has a
    validated path/query field. This API never answers that way: server.py's
    RequestValidationError handler returns 400 {"error": "invalid request"}. So the
    automatic entry states a status the app does not return and an envelope it does not
    send. The 422 that IS real (idempotency clash on POST /bookings) is referenced
    explicitly by that route and survives, because a reference is not a default.
    """
    for item in document.get("paths", {}).values():
        if not isinstance(item, dict):
            continue
        for operation in item.values():
            if not isinstance(operation, dict):
                continue
            responses = operation.get("responses", {})
            default_422 = responses.get("422")
            if isinstance(default_422, dict) and "$ref" not in default_422:
                responses.pop("422")


def _drop_unreferenced_schemas(document: dict[str, Any]) -> None:
    """Drop schema definitions that nothing in the document points at.

    FastAPI registered HTTPValidationError (and its ValidationError item) while generating
    the routes, and they outlive the 422 entries above. Left in place the docs site would
    advertise a body shape this API never sends, so reachability is computed from the
    document itself - a schema may reference another schema - and what survives is exactly
    what the contract uses.
    """
    components = document.get("components", {})
    schemas = components.get("schemas")
    if not isinstance(schemas, dict):
        return
    rest: dict[str, Any] = {key: value for key, value in document.items() if key != "components"}
    rest.update({key: value for key, value in components.items() if key != "schemas"})
    reachable: set[str] = set()
    pending = [ref for ref in _refs_in(rest) if ref.startswith(SCHEMA_REF_PREFIX)]
    while pending:
        name = pending.pop().removeprefix(SCHEMA_REF_PREFIX)
        if name in reachable or name not in schemas:
            continue
        reachable.add(name)
        pending += [ref for ref in _refs_in(schemas[name]) if ref.startswith(SCHEMA_REF_PREFIX)]
    for name in [name for name in schemas if name not in reachable]:
        schemas.pop(name)
    if not schemas:
        components.pop("schemas")


class BookingAPI(FastAPI):
    """FastAPI whose published OpenAPI carries this app's shared error components.

    FastAPI copies each route's `responses` into the operation but never builds
    components/responses, so a bare {"$ref": "#/components/responses/X"} would dangle (U4
    finding U4-2). openapi() is FastAPI's own extension point - /openapi.json, the docs
    pages and every OpenAPI consumer call it - so this is where the components join the
    document, with the result cached in self.openapi_schema exactly like FastAPI's own
    implementation. One app class, one generated document, no second source of truth.

    U5-FIX finding 4: an override of openapi() has to re-declare the arguments FastAPI would have
    passed. The first version declared five (title, version, description, routes, servers) and so
    silently dropped openapi_version, openapi_tags, terms_of_service, contact and license_info -
    attributes the app class owns. Every attribute FastAPI's own openapi() forwards is forwarded
    now, so an app configured with a contact block, tags or a different OpenAPI version publishes
    them instead of losing them to the override.

    Documentation only: nothing here changes how a request is answered.
    """

    def openapi(self) -> dict[str, Any]:
        cached = self.openapi_schema
        if cached is not None:
            return cached
        document = get_openapi(
            title=self.title,
            version=self.version,
            openapi_version=self.openapi_version,
            summary=self.summary,
            description=self.description,
            terms_of_service=self.terms_of_service,
            contact=self.contact,
            license_info=self.license_info,
            routes=self.routes,
            webhooks=self.webhooks.routes,
            tags=self.openapi_tags,
            servers=self.servers,
            separate_input_output_schemas=self.separate_input_output_schemas,
            external_docs=self.openapi_external_docs,
        )
        components = document.setdefault("components", {})
        components["responses"] = {name: dict(spec) for name, spec in SHARED_RESPONSES.items()}
        _drop_fastapi_validation_defaults(document)
        _drop_unreferenced_schemas(document)
        self.openapi_schema = document
        return document
