"""Validators for the generated JSON Schema (schema/roc-pdf.schema.json).

The off-the-shelf `jsonschema` package evaluates `oneOf` by collecting every
error of every alternative. The schema's `Block` alternatives that hold
`contents` each recurse into it, so a request with blocks nested n deep
costs about 9^n: corpus/deep-nesting, at the max_json_depth ceiling, never
finishes. `Validator` keeps every Draft 2020-12 rule and the same verdicts,
and only changes how `oneOf` searches: each alternative is tried with
`is_valid`, which stops at its first error, and the generated alternatives
of a tagged union check their `type` constant first. Errors are collected
only when no alternative, or more than one, matches.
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


def _one_of(validator, alternatives, instance, schema):
    matches = [index for index, alternative in enumerate(alternatives) if validator.evolve(schema=alternative).is_valid(instance)]
    if len(matches) == 1:
        return
    if not matches:
        errors = [error for index, alternative in enumerate(alternatives) for error in validator.descend(instance, alternative, schema_path=index)]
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
