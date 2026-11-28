// The part of Node's API the README examples use, so they type-check
// without @types/node, which the package does not depend on.

declare module "node:fs/promises" {
  export function readFile(path: string): Promise<Uint8Array>;
  export function writeFile(path: string, data: Uint8Array | string): Promise<void>;
}
