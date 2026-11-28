"""Builds the generated Python values from request JSON by reading the
generated annotations, so a test can check that the typed API expresses a
corpus request and that `to_json` writes it back exactly. Test-only: the
package itself only writes JSON."""

from __future__ import annotations

import dataclasses
import types
import typing
from collections.abc import Sequence
from typing import Any, Literal

from roc_pdf import _generated


def _hints(cls: type) -> dict[str, Any]:
    return typing.get_type_hints(cls, vars(_generated))


def _alternatives(annotation: Any) -> list[Any]:
    if typing.get_origin(annotation) in (typing.Union, types.UnionType):
        return [alternative for alternative in typing.get_args(annotation) if alternative is not type(None)]
    return [annotation]


def build(annotation: Any, value: Any) -> Any:
    """The Python value of type `annotation` whose wire JSON is `value`."""
    alternatives = _alternatives(annotation)
    if len(alternatives) > 1:
        return build(_choose(alternatives, value, annotation), value)
    annotation = alternatives[0]
    origin = typing.get_origin(annotation)
    if annotation in (str, bool, int) or origin is Literal:
        return value
    if origin is Sequence:
        (item,) = typing.get_args(annotation)
        return [build(item, element) for element in value]
    if dataclasses.is_dataclass(annotation) and isinstance(annotation, type):
        return _build_class(annotation, value)
    raise TypeError(f"cannot build {annotation!r} from {value!r}")


def _choose(alternatives: list[Any], value: Any, annotation: Any) -> Any:
    for alternative in alternatives:
        origin = typing.get_origin(alternative)
        if isinstance(value, str) and (alternative is str or (origin is Literal and value in typing.get_args(alternative))):
            return alternative
        if isinstance(value, list) and origin is Sequence:
            return alternative
        if isinstance(value, dict) and isinstance(alternative, type):
            tag = _marker(alternative, "type")
            key = _marker(alternative, "key")
            if (tag is not None and value.get("type") == tag) or (key is not None and list(value) == [key]):
                return alternative
    raise TypeError(f"no alternative of {annotation!r} matches {value!r}")


def _marker(cls: type, name: str) -> str | None:
    """A union variant's class-level `type` or `key` string. A record's own
    field of that name (`CellProps.key`) is a slot descriptor, not a marker."""
    marker = getattr(cls, name, None)
    return marker if isinstance(marker, str) else None


def _build_class(cls: type, value: dict[str, Any]) -> Any:
    hints = _hints(cls)
    names = [field.name for field in dataclasses.fields(cls)]
    key = _marker(cls, "key")
    if key is not None:
        return cls(build(hints["value"], value[key]))
    unknown = set(value) - set(names) - ({"type"} if _marker(cls, "type") is not None else set())
    if unknown:
        raise TypeError(f"{cls.__name__} has no fields {sorted(unknown)}")
    return cls(**{name: build(hints[name], value[name]) for name in names if name in value})
