#!/usr/bin/env python
"""Regenerate docs/openapi.json from the shipped app (U5-FIX finding 1, run 20261130-tdd-adoption).

docs/openapi.json is the contract the docs site renders (docs/index.html loads './openapi.json'),
while the app answers /openapi.json with its own document. Hand-maintaining the committed copy is
what let it drift: components/responses empty, no 401 on any operation, FastAPI-era 422 entries,
and $refs with nothing behind them (CRITIC-U5 finding 1). This script makes it a generated
artifact so the file is regenerated, never edited.

POLICY: generated + merged extensions.
  * The app owns the contract. Paths, methods, operations, parameters and - most importantly -
    the set of status codes each operation documents come from server.app.openapi(), the same
    document Schemathesis fuzzes and the live /openapi.json serves.
  * scripts/openapi-extensions.json owns the human layer the app cannot generate: this API answers
    with plain dicts and has no Pydantic models, so its generated document carries no request
    bodies, no response schemas, no examples, no security scheme and no servers. The extension
    supplies exactly those, plus the level-by-level prose a reader of the assessment needs.
  * The extension enriches and never restates. A status the app does not document is dropped with
    a printed note; a status the app documents is always published; `required` on a parameter stays
    with the generated document; nothing is written next to a component $ref because OpenAPI 3.0
    ignores siblings of $ref.
  * No silent failure. An extension operation the app does not have, a schema the app and the
    extension disagree about, a dangling $ref or a status that changed during the merge is a hard
    error that names the key and exits 1.

USAGE
  uv run --no-sync scripts/gen-openapi.py            regenerate and write docs/openapi.json
  uv run --no-sync scripts/gen-openapi.py --check     write nothing; exit 1 if the file on disk
                                                      is not what the app would produce
tests/test_openapi_error_contract.py asserts the same contract on the committed file, so the gate
holds even if someone edits the JSON by hand again.
"""

import argparse
import importlib
import json
import sys
from pathlib import Path
from typing import Any

REPO = Path(__file__).resolve().parents[1]
DOCS_FILE = REPO / "docs" / "openapi.json"
EXTENSIONS_FILE = REPO / "scripts" / "openapi-extensions.json"
METHODS = ("get", "post", "put", "patch", "delete")
REF_ROOT = "#/"
SCHEMAS_REF = "#/components/schemas/"


class GeneratorError(RuntimeError):
    """The merge would publish a document that is not the app's contract."""


def generated_document() -> dict[str, Any]:
    """The shipped app's own OpenAPI, copied so the merge never edits the app's cache."""
    sys.path.insert(0, str(REPO / "api"))
    server = importlib.import_module("server")
    document = server.app.openapi()
    if not isinstance(document.get("paths"), dict):
        raise GeneratorError("app.openapi() produced no paths")
    if not isinstance(document.get("components"), dict) or not isinstance(
        document["components"].get("responses"), dict
    ):
        raise GeneratorError("app.openapi() produced no components/responses to document")
    return json.loads(json.dumps(document))


def extension_layer() -> dict[str, Any]:
    """The hand-authored layer, or a hard error saying where it should be."""
    if not EXTENSIONS_FILE.is_file():
        raise GeneratorError(f"{EXTENSIONS_FILE} is missing; the hand layer has to exist")
    data = json.loads(EXTENSIONS_FILE.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise GeneratorError(f"{EXTENSIONS_FILE} must hold one JSON object")
    return data


def merge_info(document: dict[str, Any], extensions: dict[str, Any]) -> list[str]:
    """Human info text (the deployed-instance description) over the generated info."""
    info = extensions.get("info")
    if not isinstance(info, dict):
        return []
    notes = []
    target = document.setdefault("info", {})
    for field, value in info.items():
        target[field] = value
        notes.append(f"info.{field} taken from the extension layer")
    servers = extensions.get("servers")
    if isinstance(servers, list) and servers:
        document["servers"] = servers
        notes.append("servers taken from the extension layer")
    return notes


def merge_security(document: dict[str, Any], extensions: dict[str, Any]) -> list[str]:
    """X-API-Key as a securityScheme plus the document-wide security requirement."""
    notes = []
    schemes = extensions.get("securitySchemes")
    if not isinstance(schemes, dict) or not schemes:
        return notes
    components = document.setdefault("components", {})
    components["securitySchemes"] = schemes
    notes.append(f"components/securitySchemes added: {sorted(schemes)}")
    security = extensions.get("security")
    if isinstance(security, list):
        document["security"] = security
        notes.append("document-wide security requirement added")
    return notes


def merge_schemas(document: dict[str, Any], extensions: dict[str, Any]) -> list[str]:
    """Named body schemas, refused loudly if the app already publishes a different one."""
    schemas = extensions.get("schemas")
    if not isinstance(schemas, dict) or not schemas:
        return []
    published = document.setdefault("components", {}).setdefault("schemas", {})
    for name, schema in schemas.items():
        existing = published.get(name)
        if existing is not None and existing != schema:
            raise GeneratorError(f"components/schemas/{name}: app and extension disagree")
        published[name] = schema
    return [f"components/schemas/{name} added" for name in sorted(schemas)]


def merge_responses(operation: dict[str, Any], extension: dict[str, Any], label: str) -> list[str]:
    """Enrich documented statuses only; the app decides which statuses exist."""
    notes = []
    published = operation.get("responses", {})
    for code, entry in (extension.get("responses") or {}).items():
        target = published.get(code)
        if not isinstance(target, dict):
            notes.append(f"{label}: extension documents {code}, the app does not - dropped")
            continue
        if isinstance(target.get("$ref"), str):
            if "content" in entry or entry.get("$ref") not in (None, target["$ref"]):
                notes.append(
                    f"{label} {code}: shared component kept; OpenAPI 3.0 ignores siblings of $ref"
                )
            continue
        for field in ("description", "content"):
            if field in entry:
                target[field] = entry[field]
    return notes


def merge_parameters(operation: dict[str, Any], extension: dict[str, Any], label: str) -> list[str]:
    """Richer parameter text, and headers the app reads directly so it cannot document them."""
    notes = []
    published = operation.setdefault("parameters", [])
    known = {(item.get("name"), item.get("in")): item for item in published}
    for param in extension.get("parameters") or []:
        key = (param.get("name"), param.get("in"))
        target = known.get(key)
        if target is None:
            published.append(param)
            notes.append(
                f"{label}: documents {key[1]} parameter '{key[0]}' the app cannot generate"
            )
            continue
        for field, value in param.items():
            if field != "required":
                target[field] = value
    return notes


def merge_operation(operation: dict[str, Any], extension: dict[str, Any], label: str) -> list[str]:
    """One operation's human layer: prose, request body, parameters, success bodies."""
    notes = []
    for field in ("summary", "description", "requestBody"):
        if field in extension:
            operation[field] = extension[field]
    notes += merge_parameters(operation, extension, label)
    notes += merge_responses(operation, extension, label)
    return notes


def merge_operations(document: dict[str, Any], extensions: dict[str, Any]) -> list[str]:
    """Apply the extension per operation, keyed the way the generated document keys it."""
    notes = []
    paths = document.get("paths", {})
    for label, extension in extensions.items():
        method, _, path = label.partition(" ")
        operation = paths.get(path, {}).get(method.lower())
        if not isinstance(operation, dict):
            raise GeneratorError(
                f"'{label}' has no matching app operation - stale text in {EXTENSIONS_FILE.name}"
            )
        notes += merge_operation(operation, extension, label)
    return notes


def merge_document(generated: dict[str, Any], extensions: dict[str, Any]) -> dict[str, Any]:
    """Generated document plus the extension layer; the app's contract stays authoritative."""
    document = json.loads(json.dumps(generated))
    notes = []
    notes += merge_info(document, extensions)
    notes += merge_security(document, extensions)
    notes += merge_schemas(document, extensions)
    notes += merge_operations(document, extensions.get("operations") or {})
    for note in notes:
        print(f"  merge: {note}")
    return document


def collect_references(node: Any) -> list[str]:
    """Every $ref anywhere in a document."""
    found: list[str] = []
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "$ref" and isinstance(value, str):
                found.append(value)
            else:
                found += collect_references(value)
    elif isinstance(node, list):
        for value in node:
            found += collect_references(value)
    return found


def resolve_reference(document: dict[str, Any], ref: str) -> Any:
    """The node a local $ref points at, or None when nothing is behind it."""
    if not ref.startswith(REF_ROOT):
        return None
    node: Any = document
    for part in ref.removeprefix(REF_ROOT).split("/"):
        if not isinstance(node, dict) or part not in node:
            return None
        node = node[part]
    return node


def documented_statuses(document: dict[str, Any]) -> dict[str, set[str]]:
    """label -> the status codes that operation documents."""
    table: dict[str, set[str]] = {}
    for path, item in document.get("paths", {}).items():
        if not isinstance(item, dict):
            continue
        for method, operation in item.items():
            if method in METHODS and isinstance(operation, dict):
                table[f"{method.upper()} {path}"] = set(operation.get("responses", {}))
    return table


def contract_problems(generated: dict[str, Any], merged: dict[str, Any]) -> list[str]:
    """Everything that would make the published file lie about the app."""
    problems: list[str] = []
    before, after = documented_statuses(generated), documented_statuses(merged)
    if set(before) != set(after):
        problems.append(f"operations changed: {sorted(set(before) ^ set(after))}")
    for label, statuses in before.items():
        published = after.get(label)
        if published is not None and published != statuses:
            problems.append(
                f"{label}: app documents {sorted(statuses)}, file would publish {sorted(published)}"
            )
    unresolved = {
        ref for ref in collect_references(merged) if resolve_reference(merged, ref) is None
    }
    for ref in sorted(unresolved):
        problems.append(f"dangling reference: {ref}")
    named = set(merged.get("components", {}).get("schemas", {}))
    used = {
        r.removeprefix(SCHEMAS_REF) for r in collect_references(merged) if r.startswith(SCHEMAS_REF)
    }
    for name in sorted(named - used):
        problems.append(f"unreferenced schema published as contract: components/schemas/{name}")
    return problems


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--check",
        action="store_true",
        help="write nothing; exit 1 when docs/openapi.json is not what the app would produce",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        generated = generated_document()
        merged = merge_document(generated, extension_layer())
    except (GeneratorError, json.JSONDecodeError, OSError) as exc:
        print(f"gen-openapi: {exc}", file=sys.stderr)
        return 1

    problems = contract_problems(generated, merged)
    if problems:
        for problem in problems:
            print(f"gen-openapi: {problem}", file=sys.stderr)
        return 1

    payload = json.dumps(merged, indent=1, ensure_ascii=True) + "\n"
    current = DOCS_FILE.read_text(encoding="utf-8") if DOCS_FILE.is_file() else ""
    statuses = documented_statuses(merged)
    summary = (
        f"{len(statuses)} operations, "
        f"{len(merged.get('components', {}).get('responses', {}))} error components, "
        f"{len(merged.get('components', {}).get('schemas', {}))} schemas, "
        f"{len(set(collect_references(merged)))} distinct references"
    )
    if args.check:
        if payload == current:
            print(f"gen-openapi: docs/openapi.json is current ({summary})")
            return 0
        print(
            f"gen-openapi: docs/openapi.json is STALE ({summary}) - run gen-openapi.py",
            file=sys.stderr,
        )
        return 1
    DOCS_FILE.write_text(payload, encoding="utf-8")
    print(f"gen-openapi: wrote {DOCS_FILE} ({summary})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
