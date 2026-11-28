// The error classes a render throws. Every failure of the module is a
// `PdfError`; a value the wrapper refuses before calling the module (an
// unsafe integer, a bad limit, a resource that is not bytes) is a standard
// `RangeError` or `TypeError` instead, because it is a programming error in
// the caller.

import type { Diagnostic, ErrorKind } from "./generated/types.js";

/** Why the module trapped, by `rp_last_trap` (docs/contributing.md, "Traps"). */
export type TrapKind = "memory_cap" | "out_of_memory" | "roc_crashed" | "protocol" | "host_invariant" | "unclassified";

/** The base class of every error a render reports. */
export class PdfError extends Error {
  /** The diagnostics of the module's response; empty when the module trapped. */
  readonly diagnostics: readonly Diagnostic[];
  /** Whether the module stopped collecting diagnostics before the last one. */
  readonly truncated: boolean;

  constructor(message: string, diagnostics: readonly Diagnostic[], truncated: boolean, options?: ErrorOptions) {
    super(message, options);
    this.name = new.target.name;
    this.diagnostics = diagnostics;
    this.truncated = truncated;
  }
}

/**
 * The document, a resource or the request was rejected: `error` says which
 * (`invalid_request`, `invalid_resource`, `invalid_document` or
 * `unsupported_feature`), and each diagnostic points at the offending node
 * with a JSON Pointer `path` into the request.
 */
export class PdfDiagnosticsError extends PdfError {
  readonly error: ErrorKind;

  constructor(error: ErrorKind, diagnostics: readonly Diagnostic[], truncated: boolean) {
    super(describe(error, diagnostics), diagnostics, truncated);
    this.error = error;
  }
}

/**
 * A limit stopped the render: a `limit_exceeded` response (a shim limit or a
 * roc-pdf budget, named by each diagnostic's `feature`), or a trap when the
 * render's live memory reached `max_memory_bytes` (`trap` is `memory_cap`)
 * or linear memory could not grow (`out_of_memory`).
 */
export class PdfLimitError extends PdfError {
  readonly trap: "memory_cap" | "out_of_memory" | undefined;

  constructor(message: string, diagnostics: readonly Diagnostic[], truncated: boolean, trap?: "memory_cap" | "out_of_memory", options?: ErrorOptions) {
    super(message, diagnostics, truncated, options);
    this.trap = trap;
  }
}

/**
 * A defect in roc-pdf, the module or this package, never a problem with the
 * document: an `internal` response, or any trap other than a memory limit.
 * Please report it with the document that caused it.
 */
export class PdfInternalError extends PdfError {
  readonly trap: TrapKind | undefined;

  constructor(message: string, diagnostics: readonly Diagnostic[], truncated: boolean, trap?: TrapKind, options?: ErrorOptions) {
    super(message, diagnostics, truncated, options);
    this.trap = trap;
  }
}

/** `<error>: <first message> at <path>`, and how many more there are. */
export function describe(error: string, diagnostics: readonly Diagnostic[]): string {
  const first = diagnostics[0];
  if (first === undefined) return error;
  const where = first.path === undefined ? "" : ` at ${first.path === "" ? "/" : first.path}`;
  const more = diagnostics.length > 1 ? ` (and ${diagnostics.length - 1} more)` : "";
  return `${error}: ${first.message}${where}${more}`;
}
