import { test } from "node:test";
import assert from "node:assert/strict";
import { applyPacket, emptyState, safeLink, type Message, type Packet } from "../src/protocol.ts";

const message = (id: string, content: string): Message => ({ id, content, role: "assistant", timestamp: 0,
  attachments: [], activities: [], sources: [], isStreaming: true, isError: false, restored: false });
const initial: Packet = { sequence: 1, reset: true, conversationID: "chat", order: ["earlier", "live"],
  messages: [{ message: message("earlier", "unchanged") }, { message: message("live", "Hello 👋") }] };

test("stream deltas preserve earlier rows and reconcile authoritative replacements", () => {
  const first = applyPacket(emptyState(), initial);
  const next = applyPacket(first, { ...initial, sequence: 2, reset: false,
    messages: [{ message: message("live", ""), contentDelta: " — e\u0301", baseLength: "Hello 👋".length }] });
  assert.equal(next.messages.get("earlier"), first.messages.get("earlier"));
  assert.equal(next.order, first.order);
  assert.equal(next.messages.get("live")?.content, "Hello 👋 — e\u0301");
  const final = applyPacket(next, { ...initial, sequence: 3, reset: false,
    messages: [{ message: { ...message("live", "Corrected answer"), isStreaming: false } }] });
  assert.equal(final.messages.get("live")?.content, "Corrected answer");
});

test("out-of-order and stale-base packets fail atomically; full reset removes old history", () => {
  const first = applyPacket(emptyState(), initial);
  assert.throws(() => applyPacket(first, { ...initial, reset: false, sequence: 4 }));
  assert.throws(() => applyPacket(first, { ...initial, reset: false, sequence: 2,
    messages: [{ message: message("live", ""), contentDelta: "bad", baseLength: 0 }] }));
  assert.equal(first.messages.get("live")?.content, "Hello 👋");
  const reset = applyPacket(first, { sequence: 5, reset: true, conversationID: "new", order: [], messages: [] });
  assert.equal(reset.messages.size, 0);
});

test("only external web and mail links can reach the native open-link action", () => {
  assert.equal(safeLink("https://example.com/path?q=ok"), "https://example.com/path?q=ok");
  for (const value of ["javascript:alert(1)", "file:///etc/passwd", "super-chat://app/index.html", "data:text/html,<script>", "//example.com"]) {
    assert.equal(safeLink(value), undefined);
  }
});
