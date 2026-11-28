"""The runtime of the generated encoders in `_generated.py`: one check per
leaf kind and per shape, and the JSON writer.

Every encoder takes the value and its path, a Python-style description of
where the value sits (`.document.contents[2].level`), used only in error
messages. A wrong type is a `TypeError` and a value out of range a
`ValueError`, raised before anything reaches the module.
"""

from __future__ import annotations

import decimal
import json.encoder
from collections.abc import Callable, Mapping, Sequence
from typing import TypeAlias, TypeVar

JsonValue: TypeAlias = "bool | int | str | decimal.Decimal | list[JsonValue] | dict[str, JsonValue]"
"""A JSON value as the encoders produce it. A `Dec` number is a
`decimal.Decimal` (or an `int`), written exactly by `dumps`."""

Encoder: TypeAlias = Callable[[object, str], JsonValue]

T = TypeVar("T")


def where(path: str) -> str:
    return path[1:] if path.startswith(".") else (path or "the value")


def describe(value: object) -> str:
    return type(value).__name__


def instance(value: object, cls: type[T], path: str) -> T:
    if isinstance(value, cls):
        return value
    raise TypeError(f"{where(path)}: expected {cls.__name__}, got {describe(value)}")


def str_(value: object, path: str) -> str:
    if isinstance(value, str):
        return value
    raise TypeError(f"{where(path)}: expected str, got {describe(value)}")


def bool_(value: object, path: str) -> bool:
    if isinstance(value, bool):
        return value
    raise TypeError(f"{where(path)}: expected bool, got {describe(value)}")


def int_(value: object, path: str, minimum: int, maximum: int) -> int:
    """An integer within the wire type's range. A bool is refused although
    Python counts it as an int."""
    if isinstance(value, bool) or not isinstance(value, int):
        raise TypeError(f"{where(path)}: expected int, got {describe(value)}")
    if not minimum <= value <= maximum:
        raise ValueError(f"{where(path)}: {value} is outside {minimum} to {maximum}")
    return int(value)


def dec(value: object, path: str) -> int | decimal.Decimal:
    """A `Dec` number: an `int` or a finite `decimal.Decimal`. A float is
    refused, because its binary value is rarely the decimal the caller
    wrote; the module checks precision and range."""
    if isinstance(value, bool) or not isinstance(value, (int, decimal.Decimal)):
        raise TypeError(f"{where(path)}: expected int or decimal.Decimal, got {describe(value)}")
    if isinstance(value, decimal.Decimal) and not value.is_finite():
        raise ValueError(f"{where(path)}: {value} is not a finite number")
    return value


def literal(value: object, path: str, names: frozenset[str], type_name: str) -> str:
    """One of a union's payload-free JSON names."""
    if not isinstance(value, str):
        raise TypeError(f"{where(path)}: expected {type_name}, got {describe(value)}")
    if value not in names:
        raise ValueError(f"{where(path)}: {value!r} is not a {type_name}; expected one of {', '.join(map(repr, sorted(names)))}")
    return value


def list_(value: object, path: str, item: Encoder) -> list[JsonValue]:
    """A sequence other than a string or bytes, item by item."""
    if isinstance(value, (str, bytes, bytearray)) or not isinstance(value, Sequence):
        raise TypeError(f"{where(path)}: expected a sequence, got {describe(value)}")
    out: list[JsonValue] = []
    for index, element in enumerate(value):  # pyright: ignore[reportUnknownVariableType]
        out.append(item(element, f"{path}[{index}]"))
    return out


def list_of(item: Encoder) -> Encoder:
    """The encoder of a list whose items `item` encodes."""
    return lambda value, path: list_(value, path, item)


def variant(value: object, path: str, variants: Mapping[type[object], Encoder], type_name: str) -> JsonValue:
    """A value of a union by its exact class."""
    encoder = variants.get(type(value))
    if encoder is None:
        raise TypeError(f"{where(path)}: expected {type_name}, got {describe(value)}")
    return encoder(value, path)


_quote = json.encoder.encode_basestring  # pyright: ignore[reportUnknownMemberType]


def dumps(value: JsonValue) -> str:
    """Compact JSON text, with `decimal.Decimal` written exactly as decimal
    digits."""
    parts: list[str] = []
    _write(value, parts)
    return "".join(parts)


def _write(value: JsonValue, parts: list[str]) -> None:
    if isinstance(value, str):
        parts.append(_quote(value))
    elif isinstance(value, bool):
        parts.append("true" if value else "false")
    elif isinstance(value, int):
        parts.append(int.__repr__(value))
    elif isinstance(value, decimal.Decimal):
        parts.append(format(value, "f"))
    elif isinstance(value, list):
        parts.append("[")
        for index, item in enumerate(value):
            if index:
                parts.append(",")
            _write(item, parts)
        parts.append("]")
    else:
        parts.append("{")
        for index, (key, item) in enumerate(value.items()):
            if index:
                parts.append(",")
            parts.append(_quote(key))
            parts.append(":")
            _write(item, parts)
        parts.append("}")
