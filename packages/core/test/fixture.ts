import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { expect } from "vitest";

/**
 * The Forge tests read these fixtures from the repository, so the committed
 * copies have to be the ones this code generates. A plain run compares and
 * fails on a difference; `UPDATE_FIXTURES=1 pnpm test` rewrites them.
 */
export function fixture(name: string, content: unknown): void {
  const path = fileURLToPath(new URL(`../../../test/fixtures/${name}`, import.meta.url));
  const next = JSON.stringify(content, null, 2) + "\n";
  if (process.env.UPDATE_FIXTURES || !existsSync(path)) {
    writeFileSync(path, next);
    return;
  }
  // Compared as a yes or no: the files are too long for a readable difference.
  expect(readFileSync(path, "utf8") === next, `test/fixtures/${name} is out of date: run UPDATE_FIXTURES=1 pnpm test and commit it`).toBe(true);
}
