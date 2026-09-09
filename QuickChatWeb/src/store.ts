import { useSyncExternalStore } from "react";
import { applyPacket, emptyState, type Packet, type State } from "./protocol";

type Action = { type: string; id?: string; text?: string; value?: string; command?: boolean; editing?: boolean; milliseconds?: number; revision?: number };
declare global {
  interface Window {
    webkit?: { messageHandlers: { superChat: { postMessage: (action: Action & { conversationID?: string }) => Promise<unknown> } } };
    superChat: { receive: (packet: Packet) => void };
  }
}
let state = emptyState();
const listeners = new Set<() => void>();
const subscribe = (listener: () => void) => { listeners.add(listener); return () => { listeners.delete(listener); }; };
export function useChat<T>(selector: (value: State) => T): T {
  return useSyncExternalStore(subscribe, () => selector(state));
}
export const currentState = () => state;

export async function request(action: Action): Promise<unknown> {
  const bridge = window.webkit?.messageHandlers.superChat;
  if (!bridge) throw new Error("Quick Chat is not connected");
  return bridge.postMessage({ ...action, ...(state.conversationID ? { conversationID: state.conversationID } : {}) });
}

export function send(action: Action): void {
  void request(action)
    .catch(() => {
      // A hidden/stale page is not allowed to act. The next native publication
      // or presentation restores its controls without replaying the action.
    });
}

let pending: State | undefined;
let scheduled = false;
export let conversationReceivedAt = 0;
window.superChat = {
  receive(packet) {
    try {
      if (packet.reset) conversationReceivedAt = performance.now();
      pending = applyPacket(pending ?? state, packet);
    } catch {
      pending = undefined;
      send({ type: "resync" });
      return;
    }
    if (scheduled) return;
    scheduled = true;
    // Native already coalesces model tokens at 50 ms. A microtask batches calls
    // without tying delivery to rAF, which WebKit suspends in hidden windows.
    queueMicrotask(() => {
      scheduled = false;
      if (!pending) return;
      state = pending;
      pending = undefined;
      for (const listener of listeners) listener();
    });
  },
};
