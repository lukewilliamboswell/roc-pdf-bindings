// Loads roc_pdf.wasm and keeps the one instance renders use, following the
// lifecycle rules in docs/contributing.md ("Module ABI"): compile once, keep
// one instance and reuse it, and replace it after any trap or once its
// linear memory has grown past a threshold.

import { PdfInternalError } from "./errors.js";
import { METADATA } from "./metadata.js";

/** The module ABI this package speaks; `rp_abi_version()` must return it. */
export const ABI_VERSION = 4;

/** The request schema version this package writes. */
export const SCHEMA_VERSION = 1;

/** After a render, an instance whose linear memory is larger is dropped. */
export const MEMORY_THRESHOLD_BYTES = 128 * 1024 * 1024;

/** The module's exports. Every argument and result is a `u32` carried as an `i32`. */
export interface ModuleExports {
  readonly memory: WebAssembly.Memory;
  rp_abi_version(): number;
  rp_alloc(length: number): number;
  rp_add_resource(namePtr: number, nameLength: number, ptr: number, length: number): void;
  rp_render(
    jsonPtr: number,
    jsonLength: number,
    maxJsonBytes: number,
    maxJsonDepth: number,
    maxJsonItems: number,
    maxResourceCount: number,
    maxResourceBytes: number,
    maxMemoryBytes: number,
  ): number;
  rp_result_ptr(): number;
  rp_result_len(): number;
  rp_reset(): void;
  rp_last_trap(): number;
}

/**
 * Where `init` loads the module from: a URL (`file:` URLs are read from
 * disk), a `Response` or a promise of one, the module's bytes, or a compiled
 * `WebAssembly.Module`.
 */
export type InitSource = URL | Response | PromiseLike<Response> | ArrayBuffer | ArrayBufferView | WebAssembly.Module;

/** What this package was built from. */
export interface Versions {
  /** The roc-pdf release compiled into the module. */
  readonly rocPdf: string;
  /** The Roc compiler that built the module. */
  readonly roc: string;
  /** The SHA-256 of the shipped `roc_pdf.wasm`, in hex. */
  readonly wasmSha256: string;
  /** The module ABI version. */
  readonly abi: number;
  /** The request schema version. */
  readonly schema: number;
}

export function versions(): Versions {
  return { rocPdf: METADATA.rocPdf, roc: METADATA.roc, wasmSha256: METADATA.wasmSha256, abi: ABI_VERSION, schema: SCHEMA_VERSION };
}

let compiled: WebAssembly.Module | undefined;
let compiling: Promise<WebAssembly.Module> | undefined;
let current: ModuleExports | undefined;
let instancesCreated = 0;

/**
 * Loads and compiles the module. Without a source it loads the
 * `roc_pdf.wasm` shipped beside this file, once; with one it compiles that
 * source and uses it for every later render. `renderSync` needs a resolved
 * `init`; `render` calls it itself.
 */
export function init(source?: InitSource): Promise<void> {
  if (source === undefined && compiled !== undefined) return Promise.resolve();
  if (source !== undefined || compiling === undefined) {
    compiling = compile(source ?? new URL("./roc_pdf.wasm", import.meta.url));
  }
  const attempt = compiling;
  return attempt.then(
    (module) => {
      if (compiling === attempt && compiled !== module) {
        compiled = module;
        current = undefined;
      }
    },
    (error: unknown) => {
      if (compiling === attempt) compiling = undefined;
      throw error;
    },
  );
}

async function compile(source: InitSource): Promise<WebAssembly.Module> {
  if (source instanceof WebAssembly.Module) return source;
  if (source instanceof ArrayBuffer || ArrayBuffer.isView(source)) return WebAssembly.compile(source as BufferSource);
  if (source instanceof URL) {
    if (source.protocol === "file:") return WebAssembly.compile((await readFile(source)) as BufferSource);
    return compileResponse(await fetch(source));
  }
  if (typeof Response !== "undefined" && source instanceof Response) return compileResponse(source);
  if (typeof (source as PromiseLike<Response>).then === "function") return compileResponse(await source);
  throw new TypeError("roc-pdf: init takes a URL, a Response, the module's bytes or a WebAssembly.Module");
}

async function compileResponse(response: Response): Promise<WebAssembly.Module> {
  if (!response.ok) throw new Error(`roc-pdf: fetching ${response.url || "the module"} failed with HTTP status ${response.status}`);
  // Streaming compilation needs the wasm media type; without it the same
  // bytes are compiled from a buffer.
  const mediaType = response.headers.get("content-type") ?? "";
  if (typeof WebAssembly.compileStreaming === "function" && mediaType.split(";")[0]?.trim() === "application/wasm") {
    return WebAssembly.compileStreaming(response);
  }
  return WebAssembly.compile(await response.arrayBuffer());
}

// Node, Deno and Bun read a file: URL from disk. The specifier is a variable
// so bundlers targeting browsers do not try to resolve it.
const fsPromises = "node:fs/promises";

async function readFile(url: URL): Promise<Uint8Array> {
  const fs = (await import(/* webpackIgnore: true */ /* @vite-ignore */ fsPromises)) as { readFile(path: URL): Promise<Uint8Array> };
  return fs.readFile(url);
}

function checked(instance: WebAssembly.Instance): ModuleExports {
  const exports = instance.exports as unknown as ModuleExports;
  const abi = exports.rp_abi_version() >>> 0;
  if (abi !== ABI_VERSION) {
    throw new PdfInternalError(`roc-pdf: the module has ABI version ${abi}, and this package needs ${ABI_VERSION}`, [], false);
  }
  instancesCreated += 1;
  return exports;
}

/** The current instance, instantiated synchronously if there is none. */
export function instanceSync(): ModuleExports {
  if (current !== undefined) return current;
  if (compiled === undefined) throw new Error("roc-pdf: renderSync needs the module loaded; await init() first");
  current = checked(new WebAssembly.Instance(compiled, {}));
  return current;
}

/** The current instance, loading the module and instantiating it if needed. */
export async function instanceAsync(): Promise<ModuleExports> {
  await init();
  while (current === undefined) {
    const module = compiled;
    if (module === undefined) throw new Error("roc-pdf: the module is not loaded");
    const instance = await WebAssembly.instantiate(module, {});
    // Another call may have instantiated, or init replaced the module,
    // while this one waited.
    if (current === undefined && compiled === module) current = checked(instance);
  }
  return current;
}

/**
 * Called after every render with the instance it used. The instance is
 * dropped if it trapped (`trapped`) or its memory has grown past
 * `MEMORY_THRESHOLD_BYTES`; the next render creates a new one.
 */
export function release(exports: ModuleExports, trapped: boolean): void {
  if (current !== exports) return;
  if (trapped || exports.memory.buffer.byteLength > MEMORY_THRESHOLD_BYTES) current = undefined;
}

/** For this package's tests only: instance counts and the current instance's memory. */
export const testing = {
  instancesCreated: (): number => instancesCreated,
  memoryBytes: (): number | undefined => current?.memory.buffer.byteLength,
};
