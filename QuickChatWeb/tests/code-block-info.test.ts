import { test } from "node:test";
import assert from "node:assert/strict";
import { codeBlockInfo } from "../src/code-block-info.ts";

test("code headers use supplied filenames and fall back to language labels", () => {
  assert.deepEqual(codeBlockInfo("tsx", 'title="app/page.tsx"'), { language: "tsx", label: "app/page.tsx", isReact: true });
  assert.equal(codeBlockInfo("swift", "filename='My File.swift'").label, "My File.swift");
  assert.equal(codeBlockInfo("jsx", "src/App.jsx").label, "src/App.jsx");
  assert.deepEqual(codeBlockInfo("src/App.tsx"), { language: "tsx", label: "src/App.tsx", isReact: true });
  assert.equal(codeBlockInfo("swift").label, "Swift");
  assert.equal(codeBlockInfo("tsx", 'title="app/pa').label, "TypeScript React");
  assert.equal(codeBlockInfo("").label, "Plain text");
});
