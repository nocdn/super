import { test } from "node:test";
import assert from "node:assert/strict";
import { highlight } from "../src/highlight.ts";

test("equal-length middle corrections do not reuse stale highlighted text", async () => {
  const prefix = "// before\n".repeat(20);
  const suffix = "// after\n".repeat(20);
  for (const value of [1, 2]) {
    const source = `${prefix}const value = ${value}\n${suffix}`;
    const result = await highlight(source, "typescript");
    assert.ok(result);
    assert.equal(result.tokens.map(line => line.map(token => token.content).join("")).join("\n"), source);
  }
});
