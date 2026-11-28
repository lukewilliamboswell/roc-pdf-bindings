// The npm package's tests, shared by every runtime. A runner (node.mjs for
// Node, Deno and Bun; browser.html for a browser) imports the built package
// and calls runSuite with:
//
//   roc      the package (dist/index.js)
//   env.read(path)   the bytes of a file, by path from the repository root
//   env.manifest     { corpus: [{ name, resources: [file names], limits: { name: value } }] }
//   env.testing      the loader's test hook (dist/loader.js `testing`)
//   env.wasmUrl      a URL init() can load the module from
//   env.log(line)    progress output
//   env.syncInstantiation  whether this thread may instantiate the module
//                    synchronously (not a browser's main thread)
//
// It returns { passed, failed }. Every case of corpus/rejections.json,
// corpus/limits.json and corpus/acceptances.json runs, and every corpus
// entry renders through renderJson and through the typed render.

const MiB = 1024 * 1024;

export async function runSuite(roc, env) {
  const { log } = env;
  let passed = 0;
  let failed = 0;

  async function test(name, body) {
    try {
      await body();
      passed += 1;
      log(`ok   ${name}`);
    } catch (error) {
      failed += 1;
      log(`FAIL ${name}: ${error?.stack ?? error}`);
    }
  }

  const text = async (path) => new TextDecoder().decode(await env.read(path));
  const json = async (path) => JSON.parse(await text(path));
  const skeletonText = await text("corpus/skeleton/request.json");
  const skeleton = JSON.parse(skeletonText);
  const skeletonHash = (await text("corpus/skeleton/expected.sha256")).trim().split(/\s+/)[0];

  // Must run first, before anything loads the module.
  await test("renderSync before init throws", () => {
    expectThrows(() => roc.renderSync(skeleton.document, skeleton.options), Error, /await init\(\) first/);
  });

  await test("versions() names the shipped module", async () => {
    const versions = roc.versions();
    const pins = await json("pins.json");
    equal(versions.package, (await json("npm/package.json")).version, "package");
    equal(versions.rocPdf, pins.roc_pdf.version, "rocPdf");
    equal(versions.roc, pins.roc.nightly, "roc");
    equal(versions.abi, 4, "abi");
    equal(versions.schema, 1, "schema");
    equal(versions.wasmSha256, await sha256(await env.read("npm/dist/roc_pdf.wasm")), "wasmSha256");
  });

  for (const entry of env.manifest.corpus) {
    const resources = {};
    for (const name of entry.resources) resources[name] = await env.read(`corpus/${entry.name}/resources/${name}`);
    const requestText = await text(`corpus/${entry.name}/request.json`);
    const expected = (await text(`corpus/${entry.name}/expected.sha256`)).trim().split(/\s+/)[0];
    await test(`corpus ${entry.name}: renderJson matches native`, async () => {
      equal(await sha256(await roc.renderJson(requestText, resources, entry.limits)), expected, "sha256");
    });
    await test(`corpus ${entry.name}: render of the parsed document matches native`, async () => {
      const request = JSON.parse(requestText);
      equal(request.schema, 1, "schema");
      equal(await sha256(await roc.render(request.document, { ...request.options, ...entry.limits, resources })), expected, "sha256");
    });
  }

  for (const acceptance of await json("corpus/acceptances.json")) {
    await test(`acceptance '${acceptance.name}'`, async () => {
      const expected = acceptance.pdf === undefined ? skeletonHash : (await text(`corpus/${acceptance.pdf}/expected.sha256`)).trim().split(/\s+/)[0];
      equal(await sha256(await roc.renderJson(acceptance.request)), expected, "sha256");
    });
  }

  for (const rejection of await json("corpus/rejections.json")) {
    await test(`rejection '${rejection.name}'`, async () => {
      const request = "request_base64" in rejection ? fromBase64(rejection.request_base64) : rejection.request;
      const resources = Object.fromEntries(Object.entries(rejection.resources ?? {}).map(([name, encoded]) => [name, fromBase64(encoded)]));
      const error = await rejects(roc.renderJson(request, resources), errorClass(roc, rejection.error));
      equal(error.error ?? rejection.error, rejection.error, "error");
      const first = error.diagnostics[0];
      equal(first.feature, rejection.feature, "feature");
      equal(first.path, rejection.path, "path");
      if ("offset" in rejection) equal(first.offset, rejection.offset, "offset");
    });
  }

  const zeros = new Map();
  const zeroBytes = (length) => {
    if (!zeros.has(length)) zeros.set(length, new Uint8Array(length));
    return zeros.get(length);
  };
  for (const limit of await json("corpus/limits.json")) {
    await test(`limit '${limit.name}'`, async () => {
      const request = limit.request.base === "corpus" ? await text(`corpus/${limit.request.entry}/request.json`) : limitRequest(limit.request, skeletonText);
      const spec = limit.resources ?? { count: 0 };
      const resources = {};
      for (let index = 0; index < spec.count; index++) resources[`r${index}`] = zeroBytes(spec.bytes_each);
      const rendering = roc.renderJson(request, resources, limit.limits);
      if (limit.expect === "trap") {
        const error = await rejects(rendering, roc.PdfLimitError);
        equal(error.trap, "memory_cap", "trap");
      } else if (limit.expect === "skeleton") {
        equal(await sha256(await rendering), skeletonHash, "sha256");
      } else if ("pdf" in limit.expect) {
        const expected = (await text(`corpus/${limit.expect.pdf}/expected.sha256`)).trim().split(/\s+/)[0];
        equal(await sha256(await rendering), expected, "sha256");
      } else {
        const error = await rejects(rendering, errorClass(roc, limit.expect.error));
        equal(error.error ?? limit.expect.error, limit.expect.error, "error");
        equal(error.diagnostics[0].feature, limit.expect.feature, "feature");
        if ("path" in limit.expect) equal(error.diagnostics[0].path, limit.expect.path, "path");
      }
    });
  }
  zeros.clear();

  await test("the skeleton built with the generated constructors matches native", async () => {
    equal(await sha256(await roc.render(constructedSkeleton(roc), { profile: "accessible_archive" })), skeletonHash, "sha256");
  });

  await test("a U64 field takes a bigint: max_pages 2^64 - 1 renders the skeleton", async () => {
    const pdf = await roc.render(skeleton.document, { profile: "accessible_archive", max_pages: 18446744073709551615n });
    equal(await sha256(pdf), skeletonHash, "sha256");
  });

  await test("renderSync after init matches native", async () => {
    await roc.init();
    equal(await sha256(roc.renderSync(skeleton.document, skeleton.options)), skeletonHash, "sha256");
  });

  await test("the wrapper refuses values JSON or the field cannot hold exactly, before calling the module", async () => {
    const created = env.testing.instancesCreated();
    const doc = skeleton.document;
    const withFirst = (block) => ({ ...doc, contents: [block] });
    await rejects(roc.render(doc, { max_pages: 2 ** 53 }), RangeError, /\/options\/max_pages: 9007199254740992 is not a safe integer; pass a bigint/);
    await rejects(roc.render(doc, { max_pages: 1.5 }), RangeError, /\/options\/max_pages: 1\.5 is not an integer/);
    await rejects(roc.render(doc, { max_pages: 2n ** 64n }), RangeError, /outside the range of U64/);
    await rejects(roc.render(doc, { max_pages: -1n }), RangeError, /outside the range of U64/);
    await rejects(roc.render(withFirst(roc.heading({ level: 300, text: "x" }))), RangeError, /\/document\/contents\/0\/level: 300 is outside the range of U8, 0 to 255/);
    await rejects(roc.render(withFirst(roc.heading({ level: 1n, text: "x" }))), TypeError, /\/document\/contents\/0\/level: a U8 is a number, not a bigint/);
    await rejects(roc.render(withFirst(roc.heading({ level: Number.NaN, text: "x" }))), RangeError, /NaN is not an integer/);
    await rejects(roc.render({ ...doc, title: Number.POSITIVE_INFINITY }), RangeError, /\/document\/title: Infinity is not a JSON number/);
    await rejects(roc.render({ ...doc, title: new Map() }), TypeError, /\/document\/title: expected a plain object/);
    await rejects(roc.render({ ...doc, title: () => "t" }), TypeError, /\/document\/title: a value of type function cannot be written/);
    await rejects(roc.render({ ...doc, contents: [undefined] }), TypeError, /\/document\/contents\/0: a value of type undefined/);
    equal(env.testing.instancesCreated(), created, "instances created");
  });

  await test("the wrapper validates limits and resources before calling the module", async () => {
    const created = env.testing.instancesCreated();
    const doc = skeleton.document;
    await rejects(roc.render(doc, { max_json_depth: 257 }), RangeError, /max_json_depth must be an integer from 1 to 256, not 257/);
    await rejects(roc.render(doc, { max_json_depth: 0 }), RangeError, /max_json_depth must be an integer from 1 to 256, not 0/);
    await rejects(roc.render(doc, { max_json_bytes: 2 ** 32 }), RangeError, /max_json_bytes must be an integer from 1 to 4,294,967,295/);
    await rejects(roc.render(doc, { max_memory_bytes: 1.5 }), RangeError, /max_memory_bytes must be an integer/);
    await rejects(roc.render(doc, { max_resource_count: "5" }), TypeError, /max_resource_count must be a number, not string/);
    await rejects(roc.render(doc, { resources: { a: [1, 2] } }), TypeError, /resource "a" must be a Uint8Array/);
    await rejects(roc.render(doc, { resources: { "\ud800": new Uint8Array(1) } }), TypeError, /lone surrogate/);
    await rejects(roc.render(doc, []), TypeError, /options must be an object/);
    await rejects(roc.renderJson(skeletonText, {}, { max_json_dept: 3 }), TypeError, /max_json_dept is not a limit/);
    await rejects(roc.renderJson(42), TypeError, /takes the request as a string or a Uint8Array/);
    await rejects(roc.renderJson('{"schema":1,"x":"\ud800"}'), TypeError, /lone surrogate/);
    equal(env.testing.instancesCreated(), created, "instances created");
  });

  await test("limits at their ceilings, and an omitted optional field, render", async () => {
    equal(await sha256(await roc.render(skeleton.document, { ...skeleton.options, max_json_depth: 256, max_json_bytes: 4294967295 })), skeletonHash, "sha256");
    const pdf = await roc.render(skeleton.document, { profile: undefined });
    equal(new TextDecoder().decode(pdf.subarray(0, 5)), "%PDF-", "header");
  });

  await test("an unknown facade option is the module's wire.unknown_field", async () => {
    const error = await rejects(roc.render(skeleton.document, { nope: 1 }), roc.PdfDiagnosticsError);
    equal(error.error, "invalid_request", "error");
    equal(error.diagnostics[0].feature, "wire.unknown_field", "feature");
    equal(error.diagnostics[0].path, "/options/nope", "path");
    ok(error instanceof roc.PdfError && error instanceof Error, "PdfDiagnosticsError is a PdfError");
    equal(error.name, "PdfDiagnosticsError", "name");
    ok(/^invalid_request: .* at \/options\/nope$/.test(error.message), `message: ${error.message}`);
  });

  await test("one instance is reused across renders, and its memory settles", async () => {
    await roc.render(skeleton.document, skeleton.options);
    const created = env.testing.instancesCreated();
    let settled;
    for (let index = 0; index < 25; index++) {
      equal(await sha256(await roc.render(skeleton.document, skeleton.options)), skeletonHash, "sha256");
      if (index === 4) settled = env.testing.memoryBytes();
    }
    equal(env.testing.instancesCreated(), created, "instances created");
    equal(env.testing.memoryBytes(), settled, "memory after 25 renders");
  });

  // A dropped instance is replaced in the background; a synchronous runtime
  // thread (not a browser's main thread) can also instantiate on demand.
  const modes = env.syncInstantiation ? ["async", "sync after init", "sync"] : ["async", "sync after init"];
  await test(`a trap replaces the instance: ${modes.join(", ")} renders recover`, async () => {
    for (const mode of modes) {
      const created = env.testing.instancesCreated();
      const error = await rejects(roc.renderJson(skeletonText, {}, { max_memory_bytes: 262144 }), roc.PdfLimitError);
      equal(error.trap, "memory_cap", "trap");
      ok(error instanceof roc.PdfError, "PdfLimitError is a PdfError");
      ok(/max_memory_bytes/.test(error.message), `message: ${error.message}`);
      if (mode === "sync after init") await roc.init();
      const pdf = mode === "async" ? await roc.render(skeleton.document, skeleton.options) : roc.renderSync(skeleton.document, skeleton.options);
      equal(await sha256(pdf), skeletonHash, `${mode}: sha256`);
      equal(env.testing.instancesCreated(), created + 1, `${mode}: instances created`);
    }
  });

  await test("an instance whose memory grew past 128 MiB is replaced", async () => {
    await roc.render(skeleton.document, skeleton.options);
    const created = env.testing.instancesCreated();
    const error = await rejects(roc.renderJson(skeletonText, { big: new Uint8Array(140 * MiB) }), roc.PdfDiagnosticsError);
    equal(error.diagnostics[0].feature, "wire.unreferenced_resource", "feature");
    ok(!(env.testing.memoryBytes() > 128 * MiB), `memory after the large render: ${env.testing.memoryBytes()}`);
    equal(await sha256(await roc.render(skeleton.document, skeleton.options)), skeletonHash, "sha256");
    equal(env.testing.instancesCreated(), created + 1, "instances created");
    ok(env.testing.memoryBytes() < 128 * MiB, `memory ${env.testing.memoryBytes()}`);
  });

  await test("init accepts bytes, a WebAssembly.Module, a Response, a promise of one and a URL", async () => {
    const bytes = await env.read("npm/dist/roc_pdf.wasm");
    const sources = [
      ["bytes", () => bytes],
      ["ArrayBuffer", () => bytes.slice().buffer],
      ["WebAssembly.Module", () => WebAssembly.compile(bytes)],
      ["Response (application/wasm)", () => new Response(bytes, { headers: { "content-type": "application/wasm" } })],
      ["Response (other media type)", () => new Response(bytes, { headers: { "content-type": "application/octet-stream" } })],
      ["Promise<Response>", () => Promise.resolve(new Response(bytes, { headers: { "content-type": "application/wasm" } }))],
      ["URL", () => env.wasmUrl],
    ];
    for (const [name, source] of sources) {
      const created = env.testing.instancesCreated();
      await roc.init(await source());
      equal(env.testing.instancesCreated(), created + 1, `${name}: instances after init`);
      equal(await sha256(roc.renderSync(skeleton.document, skeleton.options)), skeletonHash, `${name}: sha256`);
      equal(env.testing.instancesCreated(), created + 1, `${name}: instances created`);
    }
    await rejects(roc.init("roc_pdf.wasm"), TypeError, /init takes a URL, a Response/);
    await rejects(roc.init(new Response("missing", { status: 404 })), Error, /HTTP status 404/);
  });

  return { passed, failed };
}

/** The error class a response's `error` maps to. */
function errorClass(roc, error) {
  if (error === "limit_exceeded") return roc.PdfLimitError;
  if (error === "internal") return roc.PdfInternalError;
  return roc.PdfDiagnosticsError;
}

/** The request of a corpus/limits.json case, as scripts/test.py builds it
 * (a `"base": "corpus"` request is the entry's request.json, read above). */
function limitRequest(spec, skeletonText) {
  if (spec.base === "skeleton") {
    const body = new TextEncoder().encode(skeletonText);
    const out = new Uint8Array(body.length + (spec.trailing_spaces ?? 0));
    out.set(body);
    out.fill(0x20, body.length);
    return out;
  }
  const value = "nested_arrays" in spec.title ? "[".repeat(spec.title.nested_arrays) + "]".repeat(spec.title.nested_arrays) : `[${Array(spec.title.zeros).fill("0").join(",")}]`;
  return `{"schema":1,"options":{},"document":{"language":"en","title":${value},"contents":[]}}`;
}

/** corpus/skeleton written with the constructors and string shorthands. */
function constructedSkeleton(roc) {
  const headerRow = (...labels) => ({ cells: labels.map((label) => roc.header({ scope: "column", inlines: label })) });
  const bodyRow = (label, ...cells) => ({ cells: [roc.header({ scope: "row", inlines: label }), ...cells.map((inlines) => roc.data({ inlines }))] });
  return {
    language: "en-AU",
    title: "Tax invoice HF-2026-0417",
    contents: [
      roc.title("Tax invoice HF-2026-0417"),
      roc.richParagraph([roc.strong("Harbour & Finch Pty Ltd"), " · ABN 00 123 456 789"]),
      roc.heading({ level: 1, text: "Items" }),
      roc.table({
        caption: { caption: "Items supplied under purchase order PO 88213" },
        columns: [
          { width: { share: 1 }, align: "start" },
          { width: { fixed: { points: 90 } }, align: "end" },
          { width: "content", align: "end" },
        ],
        header_rows: [headerRow("Item", "Quantity", "Amount (AUD)")],
        body_rows: [
          bodyRow("Standing desk frame", "4 × 689.00", "2,756.00"),
          bodyRow("Metropolitan delivery", "1 × 180.00", [roc.strong({ inlines: [roc.text({ text: "180.00" })] })]),
        ],
        footer_rows: [bodyRow("Total due (AUD)", [], "2,936.00")],
      }),
      roc.heading({ level: 2, text: "Payment" }),
      roc.richParagraph("Please pay by 14 October 2026."),
    ],
  };
}

async function sha256(bytes) {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
  return Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

function fromBase64(text) {
  return Uint8Array.from(atob(text), (char) => char.charCodeAt(0));
}

function equal(actual, expected, what) {
  if (actual !== expected) throw new Error(`${what}: got ${String(actual)}, expected ${String(expected)}`);
}

function ok(condition, what) {
  if (!condition) throw new Error(what);
}

function check(error, type, pattern) {
  if (!(error instanceof type)) throw new Error(`expected ${type.name}, got ${error?.name}: ${error?.message ?? error}`);
  if (pattern !== undefined && !pattern.test(error.message)) throw new Error(`${type.name} message ${JSON.stringify(error.message)} does not match ${pattern}`);
  return error;
}

function expectThrows(body, type, pattern) {
  try {
    body();
  } catch (error) {
    return check(error, type, pattern);
  }
  throw new Error(`expected ${type.name}, but nothing was thrown`);
}

async function rejects(promise, type, pattern) {
  try {
    await promise;
  } catch (error) {
    return check(error, type, pattern);
  }
  throw new Error(`expected ${type.name}, but the promise resolved`);
}
