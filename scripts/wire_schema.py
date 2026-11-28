"""Validators for the generated JSON Schema (schema/roc-pdf.schema.json).

The off-the-shelf `jsonschema` package evaluates `oneOf` by collecting every
error of every alternative. The schema's `Block` alternatives that hold
`contents` each recurse into it, so a request with blocks nested n deep
costs about 9^n: corpus/deep-nesting, at the max_json_depth ceiling, never
finishes. `Validator` keeps every Draft 2020-12 rule and the same verdicts,
and only changes how `oneOf` searches. The glue spec's alternatives differ
by a string constant, a `type` constant or a single key, so a value names at
most one of them: that one alone is checked, in one pass. A value that names
none is tried against each alternative with `is_valid`, which stops at its
first error.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

from jsonschema import Draft202012Validator, ValidationError, validators

SCHEMA_PATH = Path(__file__).resolve().parent.parent / "schema" / "roc-pdf.schema.json"

# jsonschema recurses a few frames per level of JSON, and the corpus holds a
# request at the max_json_depth ceiling of 256.
sys.setrecursionlimit(max(sys.getrecursionlimit(), 20000))


def _selected(alternatives, instance) -> list[int]:
    """The alternatives `instance` names by its shape: its `type` constant,
    its single key, or its string constant. Every alternative if none."""
    named = []
    for index, alternative in enumerate(alternatives):
        if "const" in alternative:
            if instance == alternative["const"]:
                named.append(index)
        elif isinstance(instance, dict) and "properties" in alternative:
            properties = alternative["properties"]
            if "type" in properties and "const" in properties["type"]:
                if instance.get("type") == properties["type"]["const"]:
                    named.append(index)
            elif list(instance) == list(properties):
                named.append(index)
    return named or list(range(len(alternatives)))


def _one_of(validator, alternatives, instance, schema):
    named = _selected(alternatives, instance)
    if len(named) == 1:
        # The value names one alternative; another cannot match, because
        # each has a different constant or key. One pass over it.
        errors = list(validator.descend(instance, alternatives[named[0]], schema_path=named[0]))
        if errors:
            yield ValidationError(f"{instance!r} is not valid under any of the given schemas", context=errors)
        return
    matches =[index for index, alternative in enumerate(alternatives) if validator.evolve(schema=alternative).is_valid(instance)]
    if len(matches) == 1:
        return
    if not matches:
        # Only the alternatives the value names are explained, so an error
        # deep in nested blocks is not searched for under every variant at
        # every level.
        errors = [error for index in _selected(alternatives, instance) for error in validator.descend(instance, alternatives[index], schema_path=index)]
        yield ValidationError(f"{instance!r} is not valid under any of the given schemas", context=errors)
    else:
        yield ValidationError(f"{instance!r} is valid under each of alternatives {matches}")


Validator = validators.extend(Draft202012Validator, {"oneOf": _one_of})


def load() -> dict:
    return json.loads(SCHEMA_PATH.read_text(encoding="utf-8"))


def request_validator(schema: dict | None = None):
    """Validates a request: the schema's root."""
    schema = schema or load()
    Draft202012Validator.check_schema(schema)
    return Validator(schema)


def response_validator(schema: dict | None = None):
    """Validates a rejection response: `#/$defs/Response`."""
    schema = schema or load()
    return Validator(dict(schema, **{"$ref": "#/$defs/Response"}))
