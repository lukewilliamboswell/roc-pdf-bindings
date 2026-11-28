// The corpus entries the suite renders: every corpus/<name>/ with a
// request.json, and the files of its resources/ directory. Read with
// node:fs, which Node, Deno and Bun all provide.

import { readdir, stat } from "node:fs/promises";

export async function corpusManifest(rootUrl) {
  const corpusUrl = new URL("corpus/", rootUrl);
  const corpus = [];
  for (const name of (await readdir(corpusUrl)).sort()) {
    const entryUrl = new URL(`${name}/`, corpusUrl);
    if (!(await exists(new URL("request.json", entryUrl)))) continue;
    const resourcesUrl = new URL("resources/", entryUrl);
    const resources = (await exists(resourcesUrl)) ? (await readdir(resourcesUrl)).sort() : [];
    corpus.push({ name, resources });
  }
  return { corpus };
}

async function exists(url) {
  try {
    await stat(url);
    return true;
  } catch {
    return false;
  }
}
