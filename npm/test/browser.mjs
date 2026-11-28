#!/usr/bin/env node
// Runs test/suite.mjs in headless Chrome: serves the repository root on
// 127.0.0.1, opens test/browser.html in Chrome driven by playwright-core,
// and relays the page's output.
//
//   node test/browser.mjs [--chrome /path/to/chrome]
//   node test/browser.mjs --find-chrome      # print the Chrome it would use
//
// Chrome is `--chrome`, else $CHROME, else the usual install location for
// the platform. Exits 0 when every test passes.

import { createReadStream } from "node:fs";
import { access, stat } from "node:fs/promises";
import { createServer } from "node:http";
import { extname, join, normalize, resolve, sep } from "node:path";
import process from "node:process";
import { fileURLToPath } from "node:url";
import { chromium } from "playwright-core";
import { corpusManifest } from "./manifest.mjs";

const ROOT = resolve(fileURLToPath(new URL("../../", import.meta.url)));
const TYPES = { ".html": "text/html", ".js": "text/javascript", ".mjs": "text/javascript", ".json": "application/json", ".wasm": "application/wasm" };
const CANDIDATES = {
  darwin: ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "/Applications/Chromium.app/Contents/MacOS/Chromium"],
  linux: ["/usr/bin/google-chrome", "/usr/bin/google-chrome-stable", "/usr/bin/chromium", "/usr/bin/chromium-browser"],
  win32: ["C:\\Program Files\\Google\\Chrome\\Application\\chrome.exe", "C:\\Program Files (x86)\\Google\\Chrome\\Application\\chrome.exe"],
};

async function findChrome() {
  const flag = process.argv.indexOf("--chrome");
  if (flag >= 0) return process.argv[flag + 1];
  if (process.env.CHROME) return process.env.CHROME;
  for (const candidate of CANDIDATES[process.platform] ?? []) {
    try {
      await access(candidate);
      return candidate;
    } catch {
      // Try the next one.
    }
  }
  throw new Error("Chrome not found: pass --chrome or set CHROME");
}

// `--find-chrome` prints the Chrome this script would use, or fails.
if (process.argv.includes("--find-chrome")) {
  try {
    console.log(await findChrome());
    process.exit(0);
  } catch (error) {
    console.error(error.message);
    process.exit(1);
  }
}

const manifest = JSON.stringify(await corpusManifest(new URL("../../", import.meta.url)));

const server = createServer(async (request, response) => {
  const path = decodeURIComponent(new URL(request.url, "http://localhost").pathname);
  if (path === "/favicon.ico") {
    response.writeHead(204).end();
    return;
  }
  if (path === "/__manifest.json") {
    response.writeHead(200, { "content-type": "application/json" });
    response.end(manifest);
    return;
  }
  const file = normalize(join(ROOT, path));
  if (!file.startsWith(ROOT + sep)) {
    response.writeHead(403).end();
    return;
  }
  try {
    if (!(await stat(file)).isFile()) throw new Error("not a file");
  } catch {
    response.writeHead(404).end();
    return;
  }
  response.writeHead(200, { "content-type": TYPES[extname(file)] ?? "application/octet-stream" });
  createReadStream(file).pipe(response);
});
await new Promise((ready) => server.listen(0, "127.0.0.1", ready));
const origin = `http://127.0.0.1:${server.address().port}`;

const executablePath = await findChrome();
const browser = await chromium.launch({ executablePath, headless: true });
let result;
try {
  const page = await browser.newPage();
  page.on("console", (message) => console.log(`[chrome] ${message.text()}`));
  page.on("pageerror", (error) => console.log(`[chrome] page error: ${error.stack ?? error}`));
  await page.goto(`${origin}/npm/test/browser.html`);
  await page.waitForFunction(() => window.__result !== undefined, null, { timeout: 600_000, polling: 250 });
  result = await page.evaluate(() => window.__result);
  console.log(`chrome ${browser.version()}: ${result.passed} passed, ${result.failed} failed`);
} finally {
  await browser.close();
  server.close();
}
process.exit(result?.failed === 0 && result.passed > 0 ? 0 : 1);
