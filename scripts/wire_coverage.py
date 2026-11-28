#!/usr/bin/env python3
"""Mapping and limit coverage: every tag of every wire union, and every
optional field, reachable from the request appears in at least one corpus
document, acceptance case or rejection case; and every rp_render limit has a
case in corpus/limits.json that exhausts its default and one that overrides
it.

    python3 scripts/wire_coverage.py            # report and fail on any gap
    python3 scripts/wire_coverage.py --list     # print every item and where it is first seen

The items come from the generated JSON Schema (schema/roc-pdf.schema.json),
never from a hand-maintained list, so a new tag or optional field in
Wire.roc is a gap until the corpus uses it. The schema's forms are the ones
the glue spec emits (docs/contributing.md, "Generated files"):

- an `Enum` union is `{"type": "string", "enum": [...]}`;
- a `Tagged` or `Keyed` union is a `oneOf` of `{"const": name}`, an object
  whose `type` property is `{"const": name}`, or a closed single-key object;
- a record is a closed object whose optional fields are the properties not
  in `required`.

Each request is walked against the schema from `#/$defs/Request`; a node
that matches no alternative (a rejection case's deliberate mistake) is not
descended into. The response's own unions (`ErrorKind`) are covered by the
`error` the rejection and limit cases expect.
"""

from __future__ import annotations

import argparse
import base64
import json
import sys
from pathlib import Path

from toolchain import ROOT, Failure, log, main_guard

CORPUS = ROOT / "corpus"
SCHEMA = ROOT / "schema" / "roc-pdf.schema.json"


class Walker:
    """Walks JSON values against the schema, recording which union tags,
    enum values and optional fields each value uses."""

    def __init__(self, schema: dict) -> None:
        self.defs = schema["$defs"]
        # item -> first source seen in, or None if not seen yet.
        self.items: dict[str, str | None] = {}
        self.reachable: set[str] = set()
        self.collect("Request")

    # -- The items: every union tag, enum value and optional field ---------

    def collect(self, name: str) -> None:
        if name in self.reachable:
            return
        self.reachable.add(name)
        self.collect_node(self.defs[name], name)

    def collect_node(self, node: dict, label: str) -> None:
        if "$ref" in node:
            self.collect(node["$ref"].rsplit("/", 1)[1])
        elif "enum" in node:
            for value in node["enum"]:
                self.items[f"{label} = {json.dumps(value)}"] = None
        elif "oneOf" in node:
            for alternative in node["oneOf"]:
                tag = self.tag_of(alternative)
                self.items[f"{label} tag {tag}"] = None
                self.collect_node(self.payload_of(alternative), f"{label}.{tag}")
        elif node.get("type") == "object":
            required = set(node.get("required", []))
            for field, child in node["properties"].items():
                if field == "type" and "const" in child:
                    continue
                if field not in required:
                    self.items[f"{label} field {field}"] = None
                self.collect_node(child, f"{label}.{field}")
        elif node.get("type") == "array":
            self.collect_node(node["items"], label)

    @staticmethod
    def tag_of(alternative: dict) -> str:
        if "const" in alternative:
            return alternative["const"]
        properties = alternative["properties"]
        if "type" in properties and "const" in properties["type"]:
            return properties["type"]["const"]
        (key,) = properties
        return key

    @staticmethod
    def payload_of(alternative: dict) -> dict:
        """The schema a tag's content is checked against: a tagged variant's
        object itself, a keyed tag's single value, or nothing."""
        if "const" in alternative:
            return {}
        properties = alternative["properties"]
        if "type" in properties and "const" in properties["type"]:
            return alternative
        (value,) = properties.values()
        return value

    # -- The walk ------------------------------------------------------------

    def see(self, item: str, source: str) -> None:
        if item in self.items and self.items[item] is None:
            self.items[item] = source

    def walk(self, value, source: str) -> None:
        self.walk_node(value, {"$ref": "#/$defs/Request"}, "Request", source)

    def walk_node(self, value, node: dict, label: str, source: str) -> None:
        if "$ref" in node:
            name = node["$ref"].rsplit("/", 1)[1]
            self.walk_node(value, self.defs[name], name, source)
        elif "enum" in node:
            if value in node["enum"]:
                self.see(f"{label} = {json.dumps(value)}", source)
        elif "oneOf" in node:
            for alternative in node["oneOf"]:
                if self.selects(alternative, value):
                    tag = self.tag_of(alternative)
                    self.see(f"{label} tag {tag}", source)
                    payload = self.payload_of(alternative)
                    if payload is alternative:
                        self.walk_node(value, payload, f"{label}.{tag}", source)
                    elif payload:
                        self.walk_node(value[tag], payload, f"{label}.{tag}", source)
                    return
        elif node.get("type") == "object" and isinstance(value, dict):
            required = set(node.get("required", []))
            for field, child in node["properties"].items():
                if field == "type" and "const" in child:
                    continue
                if field in value:
                    if field not in required:
                        self.see(f"{label} field {field}", source)
                    self.walk_node(value[field], child, f"{label}.{field}", source)
        elif node.get("type") == "array" and isinstance(value, list):
            for item in value:
                self.walk_node(item, node["items"], label, source)

    @staticmethod
    def selects(alternative: dict, value) -> bool:
        if "const" in alternative:
            return value == alternative["const"]
        if not isinstance(value, dict):
            return False
        properties = alternative["properties"]
        if "type" in properties and "const" in properties["type"]:
            return value.get("type") == properties["type"]["const"]
        (key,) = properties
        return list(value) == [key]


def requests() -> list[tuple[str, object]]:
    """Every request the corpus holds that is JSON: corpus documents,
    acceptance cases and rejection cases."""
    found = []
    for path in sorted(CORPUS.glob("*/request.json")):
        found.append((f"corpus/{path.parent.name}", json.loads(path.read_text(encoding="utf-8"))))
    for case in json.loads((CORPUS / "acceptances.json").read_text(encoding="utf-8")):
        found.append((f"acceptance '{case['name']}'", json.loads(case["request"])))
    for case in json.loads((CORPUS / "rejections.json").read_text(encoding="utf-8")):
        raw = base64.b64decode(case["request_base64"]) if "request_base64" in case else case["request"].encode("utf-8")
        try:
            found.append((f"rejection '{case['name']}'", json.loads(raw)))
        except (ValueError, UnicodeDecodeError):
            pass  # Not JSON: a parser case, which uses no tag.
    return found


def error_kinds(schema: dict) -> dict[str, str | None]:
    """Each `ErrorKind` value and the first rejection or limit case that
    expects it."""
    kinds: dict[str, str | None] = {value: None for value in schema["$defs"]["ErrorKind"]["enum"]}
    cases = [(f"rejection '{case['name']}'", case["error"]) for case in json.loads((CORPUS / "rejections.json").read_text(encoding="utf-8"))]
    for case in json.loads((CORPUS / "limits.json").read_text(encoding="utf-8")):
        if isinstance(case["expect"], dict) and "error" in case["expect"]:
            cases.append((f"limit '{case['name']}'", case["expect"]["error"]))
    for source, kind in cases:
        if kinds.get(kind, "") is None:
            kinds[kind] = source
    return kinds


def limit_gaps() -> list[str]:
    """Each rp_render limit (the order of its arguments in the raw harness)
    needs a case in corpus/limits.json that exhausts its default and one that
    sets it: an exhausting case expects that limit's `limit_exceeded` (a
    memory-cap trap for max_memory_bytes) without overriding it."""
    from raw_render import LIMITS

    cases = json.loads((CORPUS / "limits.json").read_text(encoding="utf-8"))
    gaps = []
    for limit in LIMITS:
        exhausts = [
            case for case in cases
            if limit not in case.get("limits", {})
            and (case["expect"] == "trap" if limit == "max_memory_bytes" else isinstance(case["expect"], dict) and case["expect"].get("feature") == f"wire.{limit}")
        ]
        overrides = [case for case in cases if limit in case.get("limits", {})]
        if not exhausts:
            gaps.append(f"limit {limit}: no case exhausts its default")
        if not overrides:
            gaps.append(f"limit {limit}: no case overrides it")
    return gaps


def corpus_gaps() -> list[str]:
    """Each corpus entry has request.json, expected.sha256 and
    provenance.json; its provenance records every file in resources/ by
    SHA-256; a licence file it names exists; and the native construction it
    names exists. (That the resource table holds exactly what the request
    references is checked by rendering: an extra resource is
    wire.unreferenced_resource and a missing one wire.missing_resource.)"""
    import hashlib

    gaps = []
    for entry in sorted(path.parent for path in CORPUS.glob("*/request.json")):
        for required in ["expected.sha256", "provenance.json"]:
            if not (entry / required).exists():
                gaps.append(f"corpus/{entry.name}: no {required}")
        if not (entry / "provenance.json").exists():
            continue
        record = json.loads((entry / "provenance.json").read_text(encoding="utf-8"))
        if not (ROOT / record.get("native", "")).is_file():
            gaps.append(f"corpus/{entry.name}: provenance names no existing native construction")
        recorded = {item["path"]: item for item in record.get("files", [])}
        for path in sorted((entry / "resources").glob("*")) if (entry / "resources").is_dir() else []:
            item = recorded.get(f"resources/{path.name}")
            if item is None:
                gaps.append(f"corpus/{entry.name}: resources/{path.name} has no provenance record")
            elif item["sha256"] != hashlib.sha256(path.read_bytes()).hexdigest():
                gaps.append(f"corpus/{entry.name}: resources/{path.name} differs from its provenance record")
        for item in recorded.values():
            if "licence_file" in item and not (entry / item["licence_file"]).is_file():
                gaps.append(f"corpus/{entry.name}: licence file {item['licence_file']} is missing")
    return gaps


def check(list_all: bool = False) -> None:
    schema = json.loads(SCHEMA.read_text(encoding="utf-8"))
    walker = Walker(schema)
    for source, request in requests():
        walker.walk(request, source)
    items = dict(walker.items)
    items.update({f"ErrorKind = {json.dumps(kind)}": source for kind, source in error_kinds(schema).items()})
    if list_all:
        for item, source in sorted(items.items()):
            print(f"{item}: {source or 'NOT COVERED'}")
    missing = sorted(item for item, source in items.items() if source is None) + limit_gaps() + corpus_gaps()
    if missing:
        raise Failure(f"{len(missing)} of {len(items)} wire items appear in no corpus document or case:\n  " + "\n  ".join(missing))
    log(f"coverage: all {len(items)} union tags, enum values and optional fields of {len(walker.reachable)} request types, and every error kind, appear in the corpus; every limit has an exhausting case and an override")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--list", action="store_true", help="print every item and the first case that uses it")
    args = parser.parse_args(argv)
    check(args.list)
    return 0


if __name__ == "__main__":
    main_guard(main)
