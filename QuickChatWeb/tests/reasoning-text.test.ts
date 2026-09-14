import test from "node:test";
import assert from "node:assert/strict";
import { plainReasoning } from "../src/reasoning-text.ts";

test("reasoning is displayed without Markdown decoration", () => {
  assert.equal(plainReasoning("**Exploring token bucket recommendations**"), "Exploring token bucket recommendations");
  assert.equal(
    plainReasoning("# Plan\n- Read [the docs](https://example.com)\n> Use `token_bucket`, _not_ ~~old mode~~"),
    "Plan\nRead the docs\nUse token_bucket, not old mode",
  );
  assert.equal(plainReasoning("**Exploring a streamed title"), "Exploring a streamed title");
  assert.equal(plainReasoning("Keep foo_bar, https://example.com/a_b, and 2 * 3"), "Keep foo_bar, https://example.com/a_b, and 2 * 3");
});
