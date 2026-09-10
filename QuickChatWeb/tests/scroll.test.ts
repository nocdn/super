import test from "node:test";
import assert from "node:assert/strict";
import { scrollFadeProgress, submissionScrollDuration, submissionScrollInset, submissionScrollProgress } from "../src/scroll.ts";

test("scroll fades grow progressively from each edge and clamp rubber-banding", () => {
  assert.deepEqual(scrollFadeProgress(0, 200), [0, 1]);
  assert.deepEqual(scrollFadeProgress(24, 200), [.5, 1]);
  assert.deepEqual(scrollFadeProgress(176, 200), [1, .5]);
  assert.deepEqual(scrollFadeProgress(200, 200), [1, 0]);
  assert.deepEqual(scrollFadeProgress(-24, 200), [0, 1]);
  assert.deepEqual(scrollFadeProgress(224, 200), [1, 0]);
  assert.deepEqual(scrollFadeProgress(0, 0), [0, 0]);
});

test("new-message scrolling uses the requested fast ease-out curve", () => {
  assert.equal(submissionScrollDuration, 450);
  assert.equal(submissionScrollInset, 8);
  assert.equal(submissionScrollProgress(0), 0);
  assert.equal(submissionScrollProgress(1), 1);
  assert.ok(submissionScrollProgress(.5) > .95 && submissionScrollProgress(.5) < 1);
});
