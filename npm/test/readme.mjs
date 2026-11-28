// The README's TypeScript examples, shared by test/types.mjs (which
// type-checks them all) and test/examples.mjs (which runs them).
//
// An example is a ```ts block. A ```ts no-run block is type-checked only,
// such as the Worker example, which needs a browser.

/** The files the README's examples read, by name, from the repository root. */
export const EXAMPLE_FILES = {
  "photo.jpg": "corpus/images/resources/drying-yard.jpg",
  "PublicSans-Regular.ttf": "corpus/coverage-blocks/resources/PublicSans-Regular.ttf",
  "PublicSans-Bold.ttf": "corpus/coverage-blocks/resources/PublicSans-Bold.ttf",
  "invoice.xml": "corpus/invoice-with-data/resources/invoice.xml",
};

/** Every ```ts block of `markdown`, in order: its source and whether it runs.
 * CRLF line endings, as a checkout that converts them has, read as LF. */
export function readmeExamples(markdown) {
  const examples = [...markdown.replace(/\r\n/g, "\n").matchAll(/^```ts( no-run)?\n([\s\S]*?)^```$/gm)].map((match) => ({ source: match[2], run: match[1] === undefined }));
  if (examples.length === 0) throw new Error("README.md has no ```ts examples");
  return examples;
}
