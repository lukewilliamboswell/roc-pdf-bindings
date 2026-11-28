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
  /** This package's version. */
  readonly package: string;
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
  return { package: METADATA.package, rocPdf: METADATA.rocPdf, roc: METADATA.roc, wasmSha256: METADATA.wasmSha256, abi: ABI_VERSION, schema: SCHEMA_VERSION };
}

// The compiled module, and the instance renders use. `compiling` and
// `instantiating` are the pending steps that will replace them.
let compiled: WebAssembly.Module | undefined;
let compiling: Promise<WebAssembly.Module> | undefined;
let current: ModuleExports | undefined;
let instantiating: Promise<void> | undefined;
let instancesCreated = 0;

/**
 * Loads, compiles and instantiates the module. Without a source it loads the
 * `roc_pdf.wasm` shipped beside this file, once; with one it compiles that
 * source and uses it for every later render. It resolves when an instance is
 * ready, so `renderSync` can run; `render` calls it itself.
 */
export async function init(source?: InitSource): Promise<void> {
  if (source !== undefined || (compiled === undefined && compiling === undefined)) {
    compiling = compile(source ?? new URL("./roc_pdf.wasm", import.meta.url));
  }
  // A later init with a source supersedes this one's compilation.
  while (compiling !== undefined) {
    const attempt = compiling;
    let module: WebAssembly.Module;
    try {
      module = await attempt;
    } catch (error) {
      if (compiling === attempt) compiling = undefined;
      throw error;
    }
    if (compiling === attempt) {
      compiling = undefined;
      if (compiled !== module) {
        compiled = module;
        current = undefined;
      }
    }
  }
  while (current === undefined) {
    if (compiled === undefined) throw new Error("roc-pdf: the module is not loaded");
    await (instantiating ?? instantiate(compiled));
  }
}

/** Instantiates `module` asynchronously and makes it current, unless something replaced it meanwhile. */
function instantiate(module: WebAssembly.Module): Promise<void> {
  const attempt = WebAssembly.instantiate(module, {}).then((instance) => {
    if (compiled === module && current === undefined) current = checked(instance);
  });
  instantiating = attempt;
  const settled = (): void => {
    if (instantiating === attempt) instantiating = undefined;
  };
  attempt.then(settled, settled);
  return attempt;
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

/**
 * The current instance. With none (after a render dropped it, before its
 * replacement is ready) it instantiates synchronously, which browsers refuse
 * on the main thread for a module this size.
 */
export function instanceSync(): ModuleExports {
  if (current !== undefined) return current;
  if (compiled === undefined) throw new Error("roc-pdf: renderSync needs the module loaded; await init() first");
  let instance: WebAssembly.Instance;
  try {
    instance = new WebAssembly.Instance(compiled, {});
  } catch (cause) {
    throw new Error(
      "roc-pdf: this thread cannot instantiate the module synchronously, as browsers' main threads cannot; " +
        "the last render replaced the instance, so await init() before the next renderSync, or render in a Worker",
      { cause },
    );
  }
  current = checked(instance);
  return current;
}

/** The current instance, loading the module and instantiating it if needed. */
export async function instanceAsync(): Promise<ModuleExports> {
  // A render that ran while this one waited may have dropped the instance.
  for (;;) {
    await init();
    if (current !== undefined) return current;
  }
}

/**
 * Called after every render with the instance it used. The instance is
 * dropped if it trapped (`trapped`) or its memory has grown past
 * `MEMORY_THRESHOLD_BYTES`, and a replacement is instantiated in the
 * background for the next render.
 */
export function release(exports: ModuleExports, trapped: boolean): void {
  if (current !== exports) return;
  if (trapped || exports.memory.buffer.byteLength > MEMORY_THRESHOLD_BYTES) {
    current = undefined;
    if (compiled !== undefined && instantiating === undefined) instantiate(compiled);
  }
}

/** For this package's tests only: instance counts and the current instance's memory. */
export const testing = {
  instancesCreated: (): number => instancesCreated,
  memoryBytes: (): number | undefined => current?.memory.buffer.byteLength,
};
