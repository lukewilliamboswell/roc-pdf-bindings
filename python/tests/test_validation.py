"""The wrapper's own checks, made before anything reaches the module: the
generated encoders (types, integer ranges, literals, union variants, the
string shorthand, omitted optional fields), the render limits, the options
and the resources."""

from __future__ import annotations

import decimal
import json
from typing import Any

import pytest
from helpers import SKELETON, SKELETON_HASH, sha256

import roc_pdf as pdf
from roc_pdf import _wire


def document(*contents: pdf.Block) -> pdf.Document:
    return pdf.Document(language="en", title="t", contents=list(contents))


def bad(value: Any) -> Any:
    """`value`, hidden from the type checker, for a test of a runtime check."""
    return value


def test_constructors_build_the_wire_json() -> None:
    assert pdf.title("Hello").to_json() == {"type": "title", "text": "Hello"}
    assert pdf.page_break().to_json() == {"type": "page_break"}
    assert pdf.line_break().to_json() == {"type": "line_break"}
    assert pdf.heading(level=2, text="h").to_json() == {"type": "heading", "level": 2, "text": "h"}
    assert pdf.PointsLength(12).to_json() == {"points": 12}
    assert pdf.spacer(pdf.MillipointsLength(1500)).to_json() == {"type": "spacer", "amount": {"millipoints": 1500}}
    assert pdf.Column(align="end", width="content").to_json() == {"align": "end", "width": "content"}
    assert pdf.TitleBlock.type == "title" and pdf.PointsLength.key == "points"


def test_a_string_is_one_text_inline() -> None:
    assert pdf.strong("bold").to_json() == {"type": "strong", "inlines": [{"type": "text", "text": "bold"}]}
    assert pdf.data(inlines="x").to_json() == {"type": "data", "inlines": [{"type": "text", "text": "x"}]}
    # A string is also one text inline as an item of an inline list.
    assert pdf.rich_paragraph(["a ", pdf.emphasis("b")]).to_json() == {
        "type": "rich_paragraph",
        "inlines": [{"type": "text", "text": "a "}, {"type": "emphasis", "inlines": [{"type": "text", "text": "b"}]}],
    }
    with pytest.raises(TypeError, match=r"inlines\[1\]: expected Inline, got int"):
        pdf.rich_paragraph(bad(["a", 1])).to_json()


def test_constructor_names_follow_the_npm_package() -> None:
    """A tag name two tagged unions share is plain in Block, Cell, Color and
    Inline and qualified elsewhere."""
    assert isinstance(pdf.text("a"), pdf.TextInline)
    assert pdf.drawing_command_text(label=pdf.Label(origin=pdf.Point(x=pdf.PointsLength(0), y=pdf.PointsLength(0)), size=pdf.PointsLength(9), text="x")).to_json()["type"] == "text"
    assert pdf.gray8(level=1).to_json() == {"type": "gray8", "level": 1}
    assert isinstance(pdf.image_source_gray8(dimensions=pdf.Dimensions(height=1, width=1), pixels="p", row_stride=1), pdf.PackedImage)
    assert isinstance(pdf.furniture_text("page"), pdf.FurnitureTextFurniture)


def test_optional_fields_are_omitted() -> None:
    assert pdf.numbered_list(items=[]).to_json() == {"type": "numbered_list", "items": []}
    assert pdf.numbered_list(items=[], start=3).to_json() == {"type": "numbered_list", "items": [], "start": 3}
    assert json.loads(pdf.request_json(document())) == {"schema": 1, "options": {}, "document": {"language": "en", "title": "t", "contents": []}}


def test_a_nominal_record_variant_is_its_record() -> None:
    reference = pdf.page_reference(destination="d", width=pdf.PointsLength(40))
    assert isinstance(reference, pdf.PageReference)
    assert reference.to_json() == {"type": "page_reference", "destination": "d", "width": {"points": 40}}
    # As a plain PageReference (a contents entry's `reference`) it has no type.
    entry = pdf.contents_entry(reference=reference, title="T")
    assert entry.to_json()["reference"] == {"destination": "d", "width": {"points": 40}}
    # A record is not its union's variant.
    with pytest.raises(TypeError, match=r"inlines\[0\]: expected Inline, got PageReference"):
        pdf.rich_paragraph(bad([pdf.PageReference(destination="d", width=pdf.PointsLength(40))])).to_json()


@pytest.mark.parametrize(
    ("value", "error", "message"),
    [
        (256, ValueError, r"contents\[0\]\.level: 256 is outside 0 to 255"),
        (-1, ValueError, r"contents\[0\]\.level: -1 is outside 0 to 255"),
        (True, TypeError, r"contents\[0\]\.level: expected int, got bool"),
        (1.0, TypeError, r"contents\[0\]\.level: expected int, got float"),
        ("1", TypeError, r"contents\[0\]\.level: expected int, got str"),
    ],
)
def test_integers_are_checked(value: object, error: type[Exception], message: str) -> None:
    with pytest.raises(error, match=message):
        pdf.render(document(pdf.heading(level=bad(value), text="h")))


def test_integer_bounds_are_exact() -> None:
    assert pdf.Options(max_pages=2**64 - 1).to_json() == {"max_pages": 2**64 - 1}
    with pytest.raises(ValueError, match="max_pages: 18446744073709551616 is outside 0 to 18446744073709551615"):
        pdf.Options(max_pages=2**64).to_json()
    assert pdf.MillipointsLength(-(2**63)).to_json() == {"millipoints": -(2**63)}
    with pytest.raises(ValueError):
        pdf.PointsLength(2**31).to_json()


def test_literals_and_variants_are_checked() -> None:
    with pytest.raises(ValueError, match=r"'a5' is not a PageSize; expected one of 'a4', 'a4_landscape', 'letter', 'letter_landscape'"):
        pdf.Options(page_size=bad("a5")).to_json()
    with pytest.raises(TypeError, match=r"profile: expected Profile, got int"):
        pdf.Options(profile=bad(1)).to_json()
    with pytest.raises(TypeError, match=r"contents\[1\]: expected Block, got TextInline"):
        pdf.render(document(pdf.title("t"), bad(pdf.text("x"))))
    with pytest.raises(TypeError, match=r"contents: expected a sequence, got str"):
        pdf.render(pdf.Document(language="en", title="t", contents=bad("x")))
    with pytest.raises(TypeError, match=r"items: expected a sequence, got str"):
        pdf.bullets(bad("abc")).to_json()
    with pytest.raises(TypeError, match=r"title: expected str, got bytes"):
        pdf.render(pdf.Document(language="en", title=bad(b"t"), contents=[]))
    with pytest.raises(TypeError, match=r"^document: expected Document, got dict"):
        pdf.render(bad({"language": "en"}))


def test_tuples_are_sequences() -> None:
    assert pdf.bullets(("a", "b")).to_json() == {"type": "bullets", "items": ["a", "b"]}


def test_dec_values() -> None:
    """No wire field is `Dec` yet; the runtime helper is exact."""
    assert _wire.dec(3, "") == 3
    assert _wire.dumps([_wire.dec(decimal.Decimal("1.25"), ""), decimal.Decimal("1E+3")]) == "[1.25,1000]"
    with pytest.raises(TypeError, match="expected int or decimal.Decimal, got float"):
        _wire.dec(0.5, ".x")
    with pytest.raises(TypeError):
        _wire.dec(True, ".x")
    with pytest.raises(ValueError, match="not a finite number"):
        _wire.dec(decimal.Decimal("NaN"), ".x")


def test_dumps_is_compact_json() -> None:
    value: _wire.JsonValue = {"a": [True, False, 1, "é\n\"x\""], "b": {}}
    assert _wire.dumps(value) == json.dumps(value, ensure_ascii=False, separators=(",", ":"))


@pytest.mark.parametrize(
    ("limits", "error", "message"),
    [
        ({"max_json_depth": 257}, ValueError, "max_json_depth is 257; it must be from 1 to 256"),
        ({"max_json_depth": 0}, ValueError, "max_json_depth is 0; it must be from 1 to 256"),
        ({"max_json_bytes": 2**32}, ValueError, "max_json_bytes is 4294967296; it must be from 1 to 4294967295"),
        ({"max_memory_bytes": True}, TypeError, "max_memory_bytes must be an int, not bool"),
        ({"max_resource_count": "8"}, TypeError, "max_resource_count must be an int, not str"),
        ({"max_pages": 3}, TypeError, "unknown limit 'max_pages'; facade options belong in the request JSON"),
    ],
)
def test_render_json_limits_are_checked(limits: dict[str, Any], error: type[Exception], message: str) -> None:
    with pytest.raises(error, match=message):
        pdf.render_json(SKELETON, **limits)


def test_limits_at_and_above_two_to_the_31() -> None:
    """u32 arguments of 2**31 or more travel as their two's complement."""
    limits: pdf.Limits = {name: 0xFFFFFFFF for name in ("max_json_bytes", "max_json_items", "max_resource_count", "max_resource_bytes", "max_memory_bytes")}
    assert sha256(pdf.render_json(SKELETON, max_json_depth=256, **limits)) == SKELETON_HASH
    assert sha256(pdf.render_json(SKELETON, max_memory_bytes=2**31)) == SKELETON_HASH


def test_render_options_are_checked() -> None:
    with pytest.raises(TypeError, match="render\\(\\): unknown option 'profle'"):
        pdf.render(document(), **bad({"profle": "archive"}))
    with pytest.raises(ValueError, match="render\\(\\): max_json_depth is 300"):
        pdf.render(document(), max_json_depth=300)
    with pytest.raises(ValueError, match="'pdf_a' is not a Profile"):
        pdf.render(document(), profile=bad("pdf_a"))


def test_resources_are_checked() -> None:
    with pytest.raises(TypeError, match="resources must be a mapping"):
        pdf.render_json(SKELETON, resources=bad([("a", b"")]))
    with pytest.raises(TypeError, match="a resource name must be a str, not bytes"):
        pdf.render_json(SKELETON, resources=bad({b"a": b""}))
    with pytest.raises(TypeError, match="resource 'a' must be bytes, bytearray or memoryview, not str"):
        pdf.render_json(SKELETON, resources=bad({"a": "text"}))
    with pytest.raises(ValueError, match="is not valid Unicode text"):
        pdf.render_json(SKELETON, resources={"\ud800": b""})
    # Each bytes-like kind reaches the module, which reports it unreferenced.
    for data in (b"\x01", bytearray(b"\x01"), memoryview(b"\x01\x02")[1:]):
        with pytest.raises(pdf.PdfDiagnosticsError, match="wire.unreferenced_resource"):
            pdf.render_json(SKELETON, resources={"unused": data})


def test_request_text_is_checked() -> None:
    with pytest.raises(ValueError, match="lone surrogate"):
        pdf.render(pdf.Document(language="en", title="\ud800", contents=[]))
    with pytest.raises(ValueError, match="lone surrogate"):
        pdf.render_json('{"title": "\ud800"}')
    with pytest.raises(TypeError, match="json must be str or bytes, not dict"):
        pdf.render_json(bad({"schema": 1}))
    # Bytes go to the module as they are: it finds invalid UTF-8 itself.
    with pytest.raises(pdf.PdfDiagnosticsError) as raised:
        pdf.render_json(b"\xff")
    assert raised.value.diagnostics[0].feature == "wire.invalid_json" and raised.value.diagnostics[0].offset == 0


def test_dataclasses_are_frozen_and_keyword_only() -> None:
    block = pdf.title("t")
    with pytest.raises(AttributeError):
        block.text = "u"  # type: ignore[misc]
    with pytest.raises(TypeError):
        pdf.HeadingBlock(1, "h")  # type: ignore[misc]
