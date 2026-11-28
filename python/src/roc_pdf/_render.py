"""Loading `roc_pdf.wasm`, calling it, and mapping its outcomes to
exceptions, following the module ABI (docs/contributing.md, "Module ABI").

- The module is compiled once per process, with wasmtime's on-disk
  compilation cache unless it is turned off.
- Each thread keeps its own store and instance, created on its first render
  and reused. An instance is dropped after any trap, and after a render that
  left its linear memory above `INSTANCE_MEMORY_THRESHOLD`.
- Every ABI value is a u32 carried as a wasm i32: arguments of 2**31 or more
  are passed as their two's complement, results are masked with
  `& 0xFFFFFFFF`.
"""

from __future__ import annotations

import ctypes
import json
import os
import threading
import typing
from collections.abc import Mapping
from dataclasses import dataclass, fields
from pathlib import Path
from typing import Any, TypedDict, Unpack

import wasmtime

from ._errors import PdfDiagnosticsError, PdfError, PdfInternalError, PdfLimitError
from ._generated import Diagnostic, Document, ErrorKind, Options, OptionsArgs, Request
from ._wire import dumps

SCHEMA_VERSION = 1
"""The request schema version this package writes and its module accepts."""

ABI_VERSION = 4
"""The module ABI this package calls (`rp_abi_version`)."""

INSTANCE_MEMORY_THRESHOLD = 128 * 1024 * 1024
"""An instance whose linear memory is larger than this after a render is
dropped, so one large render does not hold its memory for the life of the
thread."""

CACHE_ENVIRONMENT = "ROC_PDF_COMPILATION_CACHE"
"""`0` turns wasmtime's compilation cache off, `1` (or unset) leaves it on."""

MAX_JSON_DEPTH_CEILING = 256

# The rp_render limit arguments, in order.
LIMIT_NAMES = ("max_json_bytes", "max_json_depth", "max_json_items", "max_resource_count", "max_resource_bytes", "max_memory_bytes")

# rp_last_trap values, by kind.
TRAPS = ("none", "memory_cap", "out_of_memory", "roc_crashed", "protocol", "host_invariant", "unclassified")

_MODULE_FILE = Path(__file__).with_name("roc_pdf.wasm")
_BUILD_INFO_FILE = Path(__file__).with_name("_build_info.json")
_OPTION_NAMES = frozenset(field.name for field in fields(Options))
_ERROR_KINDS = frozenset(typing.get_args(ErrorKind))

Resource: typing.TypeAlias = bytes | bytearray | memoryview
"""The bytes of one resource."""


class Limits(TypedDict, total=False):
    """The six render limits (docs/limits.md). Each is 1 to 4,294,967,295,
    and `max_json_depth` at most 256; an omitted limit keeps its default."""

    max_json_bytes: int
    max_json_depth: int
    max_json_items: int
    max_resource_count: int
    max_resource_bytes: int
    max_memory_bytes: int


class RenderOptions(OptionsArgs, Limits, total=False):
    """The keyword arguments of `render`: the fields of `Options` and the
    render limits."""


@dataclass(frozen=True, kw_only=True, slots=True)
class Versions:
    """What this package was built from."""

    package: str
    """This package's version."""
    roc_pdf: str
    """The roc-pdf release inside the module."""
    roc: str
    """The Roc compiler that built the module."""
    module_sha256: str
    """The SHA-256 of the bundled `roc_pdf.wasm`."""
    abi: int
    """The module ABI version."""


def versions() -> Versions:
    """The versions this package was built from. Does not load the module."""
    info = json.loads(_BUILD_INFO_FILE.read_text(encoding="utf-8"))
    return Versions(package=info["package"], roc_pdf=info["roc_pdf"], roc=info["roc"], module_sha256=info["module_sha256"], abi=ABI_VERSION)


@dataclass(frozen=True, slots=True)
class _Loaded:
    engine: wasmtime.Engine
    module: wasmtime.Module
    cache: bool | str


_lock = threading.Lock()
_loaded: _Loaded | None = None
_local = threading.local()


def _cache_setting(compilation_cache: bool | str | os.PathLike[str] | None) -> bool | str:
    if compilation_cache is None:
        value = os.environ.get(CACHE_ENVIRONMENT, "1")
        if value not in ("0", "1"):
            raise ValueError(f"{CACHE_ENVIRONMENT} is {value!r}; set it to 0 or 1")
        return value == "1"
    if isinstance(compilation_cache, bool):
        return compilation_cache
    return os.fspath(compilation_cache)


def init(*, compilation_cache: bool | str | os.PathLike[str] | None = None) -> None:
    """Compile the module now rather than on the first render.

    `compilation_cache` is True for wasmtime's on-disk compilation cache in
    its default location, False for none, or the path of a wasmtime cache
    configuration file. None (the default) reads `ROC_PDF_COMPILATION_CACHE`,
    and the cache is on unless that is `0`. The module is compiled once per
    process: once it is, `init()` does nothing and `init` with a different
    setting is an error.
    """
    _load(None if compilation_cache is None else _cache_setting(compilation_cache))


def _load(cache: bool | str | None = None) -> _Loaded:
    global _loaded
    with _lock:
        if _loaded is not None:
            if cache is not None and cache != _loaded.cache:
                raise RuntimeError(f"the module is already compiled with compilation_cache={_loaded.cache!r}")
            return _loaded
        setting = _cache_setting(None) if cache is None else cache
        config = wasmtime.Config()
        if setting is not False:
            config.cache = setting
        engine = wasmtime.Engine(config)
        module = wasmtime.Module.from_file(engine, str(_MODULE_FILE))  # pyright: ignore[reportUnknownMemberType]
        _loaded = _Loaded(engine, module, setting)
        return _loaded


def _u32(value: int) -> int:
    return value - (1 << 32) if value >= 1 << 31 else value


class _Instance:
    """One store and instance of the module, used by one thread."""

    def __init__(self, loaded: _Loaded) -> None:
        self.store = wasmtime.Store(loaded.engine)
        exports = wasmtime.Instance(self.store, loaded.module, []).exports(self.store)
        memory = exports["memory"]
        if not isinstance(memory, wasmtime.Memory):
            raise PdfInternalError("the module does not export its memory", error="internal")
        self.memory = memory
        self.functions: dict[str, wasmtime.Func] = {}
        for name in ("rp_abi_version", "rp_alloc", "rp_add_resource", "rp_render", "rp_result_ptr", "rp_result_len", "rp_reset", "rp_last_trap"):
            function = exports[name]
            if not isinstance(function, wasmtime.Func):
                raise PdfInternalError(f"the module does not export the function {name}", error="internal")
            self.functions[name] = function
        abi = self.call("rp_abi_version")
        if abi != ABI_VERSION:
            raise PdfInternalError(f"the module has ABI version {abi}; this package calls version {ABI_VERSION}", error="internal")

    def call(self, name: str, *args: int) -> int:
        result = self.functions[name](self.store, *map(_u32, args))
        return result & 0xFFFFFFFF if isinstance(result, int) else 0

    def base(self, ptr: int, length: int) -> int:
        """The host address of `length` bytes at `ptr` in linear memory."""
        if ptr + length > self.memory.data_len(self.store):
            raise PdfInternalError(f"the module returned {length} bytes at {ptr}, outside its memory", error="internal")
        return ctypes.addressof(self.memory.data_ptr(self.store).contents) + ptr

    def put(self, data: bytes | bytearray) -> int:
        """Copies `data` into a new `rp_alloc` buffer and returns its address
        (0 for no bytes)."""
        length = len(data)
        if length == 0:
            return 0
        ptr = self.call("rp_alloc", length)
        source = data if isinstance(data, bytes) else (ctypes.c_char * length).from_buffer(data)
        ctypes.memmove(self.base(ptr, length), source, length)
        return ptr

    def take_result(self) -> bytes:
        ptr = self.call("rp_result_ptr")
        length = self.call("rp_result_len")
        result = ctypes.string_at(self.base(ptr, length), length) if length else b""
        self.call("rp_reset")
        return result

    def memory_bytes(self) -> int:
        return self.memory.data_len(self.store)


def _instance() -> _Instance:
    instance: _Instance | None = getattr(_local, "instance", None)
    if instance is None:
        instance = _Instance(_load())
        _local.instance = instance
    return instance


def _drop_instance() -> None:
    _local.instance = None


def _render_raw(request: bytes, resources: list[tuple[bytes, bytes | bytearray]], limits: tuple[int, ...]) -> bytes:
    instance = _instance()
    try:
        for name, data in resources:
            name_ptr = instance.put(name)
            data_ptr = instance.put(data)
            instance.call("rp_add_resource", name_ptr, len(name), data_ptr, len(data))
        status = instance.call("rp_render", instance.put(request), len(request), *limits)
        result = instance.take_result()
    except wasmtime.Trap:
        kind = instance.call("rp_last_trap")
        _drop_instance()
        raise _trap_error(kind, limits) from None
    except BaseException:
        # The instance may hold buffers of the abandoned call.
        _drop_instance()
        raise
    if instance.memory_bytes() > INSTANCE_MEMORY_THRESHOLD:
        _drop_instance()
    if status == 0:
        return result
    if status == 1:
        raise _response_error(result)
    raise PdfInternalError(f"rp_render returned status {status}", error="internal")


def _trap_error(kind: int, limits: tuple[int, ...]) -> PdfError:
    name = TRAPS[kind] if kind < len(TRAPS) else str(kind)
    if name == "memory_cap":
        cap = limits[LIMIT_NAMES.index("max_memory_bytes")] or "its default"
        return PdfLimitError(f"limit_exceeded: the render's live memory passed max_memory_bytes ({cap})", error="limit_exceeded", trap=name)
    if name == "out_of_memory":
        return PdfLimitError(
            "limit_exceeded: the module's memory could not grow (the 4 GiB wasm32 ceiling or the embedder's own limit)",
            error="limit_exceeded",
            trap=name,
        )
    return PdfInternalError(f"internal: the module trapped ({name}), a defect in roc-pdf or the bindings", error="internal", trap=name)


def _diagnostic(member: dict[str, Any]) -> Diagnostic:
    arguments: dict[str, Any] = {key: tuple(typing.cast("list[object]", value)) if isinstance(value, list) else value for key, value in member.items()}
    diagnostic = Diagnostic(**arguments)
    diagnostic.to_json()
    return diagnostic


def _response_error(result: bytes) -> PdfError:
    try:
        response = json.loads(result)
        error = response["error"]
        truncated = response["truncated"]
        diagnostics = tuple(_diagnostic(member) for member in response["diagnostics"])
        if error not in _ERROR_KINDS or not isinstance(truncated, bool) or not diagnostics:
            raise ValueError(f"error {error!r}, truncated {truncated!r}, {len(diagnostics)} diagnostics")
    except (ValueError, KeyError, TypeError) as problem:
        return PdfInternalError(f"internal: the module's response is not a Wire.Response: {problem}", error="internal")
    first = diagnostics[0]
    message = f"{error}: {first.message}"
    if first.feature is not None:
        message += f" ({first.feature})"
    if first.path is not None:
        message += f" at {first.path or '/'}"
    if len(diagnostics) > 1:
        message += f"; and {len(diagnostics) - 1} more" + (", truncated" if truncated else "")
    kind = PdfLimitError if error == "limit_exceeded" else PdfInternalError if error == "internal" else PdfDiagnosticsError
    return kind(message, error=error, diagnostics=diagnostics, truncated=truncated)


def _limit_args(limits: Mapping[str, object], caller: str) -> tuple[int, ...]:
    args: list[int] = []
    for name in LIMIT_NAMES:
        if name not in limits:
            args.append(0)
            continue
        value = limits[name]
        if isinstance(value, bool) or not isinstance(value, int):
            raise TypeError(f"{caller}: {name} must be an int, not {type(value).__name__}")
        ceiling = MAX_JSON_DEPTH_CEILING if name == "max_json_depth" else 0xFFFFFFFF
        if not 1 <= value <= ceiling:
            raise ValueError(f"{caller}: {name} is {value}; it must be from 1 to {ceiling}")
        args.append(value)
    return tuple(args)


def _resource_list(resources: object, caller: str) -> list[tuple[bytes, bytes | bytearray]]:
    """The resources as UTF-8 names and bytes, checked: callers without a
    type checker reach this with anything."""
    if resources is None:
        return []
    if not isinstance(resources, Mapping):
        raise TypeError(f"{caller}: resources must be a mapping of names to bytes, not {type(resources).__name__}")
    out: list[tuple[bytes, bytes | bytearray]] = []
    for name, data in typing.cast("Mapping[object, object]", resources).items():
        if not isinstance(name, str):
            raise TypeError(f"{caller}: a resource name must be a str, not {type(name).__name__}")
        try:
            encoded = name.encode("utf-8")
        except UnicodeEncodeError as problem:
            raise ValueError(f"{caller}: the resource name {name!r} is not valid Unicode text") from problem
        if isinstance(data, memoryview):
            data = data.tobytes()
        if not isinstance(data, (bytes, bytearray)):
            raise TypeError(f"{caller}: resource {name!r} must be bytes, bytearray or memoryview, not {type(data).__name__}")
        out.append((encoded, data))
    return out


def _utf8(text: str, caller: str) -> bytes:
    try:
        return text.encode("utf-8")
    except UnicodeEncodeError as problem:
        raise ValueError(f"{caller}: the request holds a lone surrogate at character {problem.start}, which UTF-8 cannot encode") from problem


def _request(document: Document, options: Mapping[str, object], caller: str) -> str:
    unknown = sorted(name for name in options if name not in _OPTION_NAMES)
    if unknown:
        raise TypeError(f"{caller}: unknown option {unknown[0]!r}")
    facade: dict[str, Any] = dict(options)
    request = Request(schema=SCHEMA_VERSION, options=Options(**facade), document=document)
    return dumps(request.to_json())


def request_json(document: Document, **options: Unpack[OptionsArgs]) -> str:
    """The request JSON `render(document, **options)` sends, without the
    render limits, which are not part of it. Checks the document as
    `render` does."""
    return _request(document, options, "request_json()")


def render(document: Document, *, resources: Mapping[str, Resource] | None = None, **options: Unpack[RenderOptions]) -> bytes:
    """Render `document` to PDF bytes.

    `resources` maps each resource name the document uses (font, image and
    attachment bytes) to its bytes. `options` are the fields of `Options`
    (`profile`, `page_size`, the budgets, ...) and the six render limits of
    `Limits`.

    Raises TypeError or ValueError for a value the wire types cannot hold,
    before anything is rendered; PdfDiagnosticsError, PdfLimitError or
    PdfInternalError when the module rejects the request.
    """
    caller = "render()"
    limit_values = {name: value for name, value in options.items() if name in LIMIT_NAMES}
    facade = {name: value for name, value in options.items() if name not in LIMIT_NAMES}
    request = _utf8(_request(document, facade, caller), caller)
    return _render_raw(request, _resource_list(resources, caller), _limit_args(limit_values, caller))


def render_json(json: str | bytes, *, resources: Mapping[str, Resource] | None = None, **limits: Unpack[Limits]) -> bytes:
    """Render a request the caller serialised: `json` is the request JSON
    (docs/wire-format.md, schema/roc-pdf.schema.json) as text or UTF-8
    bytes. Its options are in the JSON; the keyword arguments are only the
    render limits. Raises as `render` does, and the module checks the JSON."""
    caller = "render_json()"
    unknown = sorted(name for name in limits if name not in LIMIT_NAMES)
    if unknown:
        raise TypeError(f"{caller}: unknown limit {unknown[0]!r}; facade options belong in the request JSON")
    source = typing.cast(object, json)  # checked: callers without a type checker pass anything
    if isinstance(source, str):
        request = _utf8(source, caller)
    elif isinstance(source, (bytes, bytearray)):
        request = bytes(source)
    elif isinstance(source, memoryview):
        request = typing.cast("memoryview[int]", source).tobytes()
    else:
        raise TypeError(f"{caller}: json must be str or bytes, not {type(source).__name__}")
    return _render_raw(request, _resource_list(resources, caller), _limit_args(limits, caller))
