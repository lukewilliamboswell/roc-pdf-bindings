// render, renderSync and renderJson: options, limits and resources in, PDF
// bytes or a typed error out, over the call protocol in docs/contributing.md
// ("Module ABI").

import { PdfDiagnosticsError, PdfInternalError, PdfLimitError, describe, type TrapKind } from "./errors.js";
import { encodeRequest, type Document, type Options, type Response as WireResponse } from "./generated/types.js";
import { SCHEMA_VERSION, instanceAsync, instanceSync, release, type ModuleExports } from "./loader.js";

/**
 * The six limits every render runs under (docs/limits.md). An omitted limit
 * keeps its default. Each is an integer from 1 to 4,294,967,295, and
 * `max_json_depth` at most 256.
 */
export interface Limits {
  /** Size of the request JSON in bytes. Default 16 MiB. */
  max_json_bytes?: number;
  /** Nesting depth of arrays and objects in the request JSON. Default 128, at most 256. */
  max_json_depth?: number;
  /** Items in any one JSON array, or members in any one object. Default 1,000,000. */
  max_json_items?: number;
  /** Entries in the resource table. Default 1,024. */
  max_resource_count?: number;
  /** Total bytes of all resources. Default 256 MiB. */
  max_resource_bytes?: number;
  /** Live bytes the render holds in the module's memory. Default 1 GiB. */
  max_memory_bytes?: number;
}

/** Fonts, images and attached files by name; a document names them in its `bytes` and `pixels` fields. */
export type Resources = { readonly [name: string]: Uint8Array };

/** The document's options (profile, page size, theme, fonts, roc-pdf's budgets), the limits, and the resources. */
export interface RenderOptions extends Options, Limits {
  resources?: Resources;
}

// The limits and `resources` share RenderOptions with the facade options, so
// no facade option may take one of their names.
type AssertNever<T extends never> = T;
type _NoOptionClash = AssertNever<Extract<keyof Options, keyof Limits | "resources">>;

// The order of the limit arguments of rp_render.
const LIMIT_NAMES = ["max_json_bytes", "max_json_depth", "max_json_items", "max_resource_count", "max_resource_bytes", "max_memory_bytes"] as const;
const MAX_JSON_DEPTH_CEILING = 256;
const MAX_U32 = 0xffff_ffff;

// rp_last_trap values, by kind.
const TRAPS: readonly (TrapKind | "none")[] = ["none", "memory_cap", "out_of_memory", "roc_crashed", "protocol", "host_invariant", "unclassified"];

type LimitArgs = readonly [number, number, number, number, number, number];

interface Prepared {
  readonly json: Uint8Array;
  readonly resources: readonly (readonly [name: Uint8Array, bytes: Uint8Array])[];
  readonly limits: LimitArgs;
}

const encoder = new TextEncoder();

/** Renders `document` to PDF bytes, loading the module on first use. */
export async function render(document: Document, options?: RenderOptions): Promise<Uint8Array> {
  const request = prepare(document, options);
  return call(await instanceAsync(), request);
}

/** Renders `document` to PDF bytes on this thread. Needs a resolved `init()`. */
export function renderSync(document: Document, options?: RenderOptions): Uint8Array {
  const request = prepare(document, options);
  return call(instanceSync(), request);
}

/**
 * Renders a request serialised elsewhere: JSON text or its UTF-8 bytes in
 * the request format (`{ "schema": 1, "options": ..., "document": ... }`),
 * with its resources and limits.
 */
export async function renderJson(json: string | Uint8Array, resources?: Resources, limits?: Limits): Promise<Uint8Array> {
  let bytes: Uint8Array;
  if (typeof json === "string") {
    if (!isWellFormed(json)) throw new TypeError("roc-pdf: the request JSON holds a lone surrogate, which UTF-8 cannot encode");
    bytes = encoder.encode(json);
  } else if (json instanceof Uint8Array) {
    bytes = json;
  } else {
    throw new TypeError("roc-pdf: renderJson takes the request as a string or a Uint8Array");
  }
  if (limits !== undefined) {
    if (!isObject(limits)) throw new TypeError("roc-pdf: limits must be an object");
    for (const key of Object.keys(limits)) {
      if (!(LIMIT_NAMES as readonly string[]).includes(key)) throw new TypeError(`roc-pdf: ${key} is not a limit; the limits are ${LIMIT_NAMES.join(", ")}`);
    }
  }
  const request: Prepared = { json: bytes, resources: resourceTable(resources), limits: limitArgs(limits ?? {}) };
  return call(await instanceAsync(), request);
}

function prepare(document: Document, options: RenderOptions = {}): Prepared {
  if (!isObject(options)) throw new TypeError("roc-pdf: options must be an object");
  const { resources, max_json_bytes, max_json_depth, max_json_items, max_resource_count, max_resource_bytes, max_memory_bytes, ...facade } = options;
  const limits = limitArgs({ max_json_bytes, max_json_depth, max_json_items, max_resource_count, max_resource_bytes, max_memory_bytes });
  const json = encoder.encode(encodeRequest({ schema: SCHEMA_VERSION, options: facade, document }));
  return { json, resources: resourceTable(resources), limits };
}

function limitArgs(limits: Limits): LimitArgs {
  const [a, b, c, d, e, f] = LIMIT_NAMES.map((name) => limitArg(name, limits[name]));
  return [a!, b!, c!, d!, e!, f!];
}

/** A limit as its rp_render argument; 0 selects the default. */
function limitArg(name: (typeof LIMIT_NAMES)[number], value: unknown): number {
  if (value === undefined) return 0;
  const max = name === "max_json_depth" ? MAX_JSON_DEPTH_CEILING : MAX_U32;
  if (typeof value !== "number") throw new TypeError(`roc-pdf: ${name} must be a number, not ${typeof value}`);
  if (!Number.isInteger(value) || value < 1 || value > max) {
    throw new RangeError(`roc-pdf: ${name} must be an integer from 1 to ${max.toLocaleString("en-US")}, not ${value}`);
  }
  return value;
}

function resourceTable(resources: Resources | undefined): Prepared["resources"] {
  if (resources === undefined) return [];
  if (!isObject(resources)) throw new TypeError("roc-pdf: resources must be an object of names to Uint8Array");
  return Object.keys(resources).map((name) => {
    const bytes = resources[name];
    if (!(bytes instanceof Uint8Array)) throw new TypeError(`roc-pdf: resource ${JSON.stringify(name)} must be a Uint8Array`);
    if (!isWellFormed(name)) throw new TypeError(`roc-pdf: resource name ${JSON.stringify(name)} holds a lone surrogate`);
    return [encoder.encode(name), bytes] as const;
  });
}

function isObject(value: unknown): value is object {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/** No lone surrogate, which TextEncoder would replace silently. */
function isWellFormed(text: string): boolean {
  for (let index = 0; index < text.length; index++) {
    const unit = text.charCodeAt(index);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      const next = text.charCodeAt(index + 1);
      if (!(next >= 0xdc00 && next <= 0xdfff)) return false;
      index += 1;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      return false;
    }
  }
  return true;
}

/** Copies `bytes` into a new rp_alloc buffer and returns its address, or 0 for none. */
function put(exports: ModuleExports, bytes: Uint8Array): number {
  if (bytes.length === 0) return 0;
  const ptr = exports.rp_alloc(bytes.length) >>> 0;
  // rp_alloc may grow memory, which replaces memory.buffer.
  new Uint8Array(exports.memory.buffer, ptr, bytes.length).set(bytes);
  return ptr;
}

/** One request through the call protocol, on `exports`. */
function call(exports: ModuleExports, request: Prepared): Uint8Array {
  let status: number;
  let result: Uint8Array;
  try {
    for (const [name, bytes] of request.resources) {
      const namePtr = put(exports, name);
      const ptr = put(exports, bytes);
      exports.rp_add_resource(namePtr, name.length, ptr, bytes.length);
    }
    const jsonPtr = put(exports, request.json);
    status = exports.rp_render(jsonPtr, request.json.length, ...request.limits) >>> 0;
    const ptr = exports.rp_result_ptr() >>> 0;
    const length = exports.rp_result_len() >>> 0;
    result = new Uint8Array(exports.memory.buffer, ptr, length).slice();
    exports.rp_reset();
  } catch (cause) {
    release(exports, true);
    throw trapError(exports, cause);
  }
  release(exports, false);
  if (status === 0) return result;
  if (status === 1) throw responseError(result);
  throw new PdfInternalError(`roc-pdf: rp_render returned status ${status}`, [], false);
}

/** The error for a call that threw, by the kind the trapped instance records. */
function trapError(exports: ModuleExports, cause: unknown): Error {
  let kind = 0;
  try {
    kind = exports.rp_last_trap() >>> 0;
  } catch {
    kind = 0;
  }
  const trap = TRAPS[kind];
  if (trap === "memory_cap") {
    return new PdfLimitError("roc-pdf: the render's live memory reached max_memory_bytes", [], false, trap, { cause });
  }
  if (trap === "out_of_memory") {
    return new PdfLimitError("roc-pdf: the module's memory could not grow: the 4 GiB wasm32 ceiling or the runtime's memory limit", [], false, trap, { cause });
  }
  if (trap === "none" || trap === undefined) {
    return new PdfInternalError(`roc-pdf: the render failed without a trap: ${String(cause)}`, [], false, undefined, { cause });
  }
  return new PdfInternalError(`roc-pdf: the module trapped (${trap})`, [], false, trap, { cause });
}

const decoder = new TextDecoder("utf-8", { fatal: true });

/** The error a diagnostics response maps to, by its `error`. */
function responseError(bytes: Uint8Array): Error {
  let response: WireResponse;
  try {
    response = JSON.parse(decoder.decode(bytes)) as WireResponse;
  } catch (cause) {
    return new PdfInternalError("roc-pdf: the module returned diagnostics that are not JSON", [], false, undefined, { cause });
  }
  const { error, diagnostics, truncated } = response;
  if (error === "limit_exceeded") return new PdfLimitError(describe(error, diagnostics), diagnostics, truncated);
  if (error === "internal") return new PdfInternalError(describe(error, diagnostics), diagnostics, truncated);
  return new PdfDiagnosticsError(error, diagnostics, truncated);
}
