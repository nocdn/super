export interface Attachment {
  id: string; filename: string; displayName: string; displayExtension: string;
  isImage: boolean; thumbnail?: string;
}
export interface Activity {
  id: string; kind: "reasoning" | "search" | "readPages"; title: string;
  details: string[]; content: string; status: "active" | "completed" | "failed" | "cancelled";
}
export interface Message {
  id: string; role: "user" | "assistant" | "system"; content: string;
  timestamp: number; attachments: Attachment[]; activities: Activity[];
  sources: { url: string; title: string }[]; workStartedAt?: number; workEndedAt?: number;
  metrics?: { outputTokenCount: number; generationDuration?: number };
  isStreaming: boolean; isError: boolean; restored: boolean;
}
export interface Option { id: string; title: string }
export interface Controls {
  draft: string; draftRevision: number; draftAcknowledgement: number; attachments: Attachment[]; converting: string[];
  editingID?: string; editedText: string; editedAttachments: Attachment[]; editedConverting: string[];
  canSubmitEdit: boolean; isShowingHistory: boolean; historySearch: string;
  history: { id: string; title: string; subtitle: string }[];
  historyLoading: boolean; historyFailed: boolean; selectedHistoryID?: string; canUndoDelete: boolean;
  sendMode: "send" | "stop" | "queued"; sendEnabled: boolean; generating: boolean; initializing: boolean;
  searchVisible: boolean; searchEnabled: boolean; searchAvailable: boolean;
  provider: string; providers: Option[]; model: string; models: Option[]; effort: string; efforts: Option[];
  autoCollapse: boolean; alwaysCollapse: boolean; promptHistoryActive: boolean;
  focusGeneration: number; dismissalGeneration: number; bottomGeneration: number;
  notice: boolean; attachmentError?: string;
}
export interface Packet {
  sequence: number; reset: boolean; conversationID: string; order: string[];
  messages: { message: Message; contentDelta?: string; baseLength?: number }[];
  controls?: Controls;
}
export interface State {
  sequence: number; conversationID: string; order: string[];
  messages: Map<string, Message>; controls?: Controls;
}
export const emptyState = (): State => ({ sequence: 0, conversationID: "", order: [], messages: new Map() });

/** Apply the entire packet atomically. A failed delta never leaves mixed chats. */
export function applyPacket(previous: State, packet: Packet): State {
  if (!packet.reset && (packet.conversationID !== previous.conversationID || packet.sequence !== previous.sequence + 1)) {
    throw new Error("Transcript needs a full state");
  }
  const messages = packet.reset ? new Map<string, Message>() : new Map(previous.messages);
  for (const patch of packet.messages) {
    let message = patch.message;
    if (patch.contentDelta !== undefined) {
      const old = messages.get(message.id);
      if (!old || old.content.length !== patch.baseLength) throw new Error("Transcript delta is out of date");
      message = { ...message, content: old.content + patch.contentDelta };
    }
    messages.set(message.id, message);
  }
  const ids = new Set(packet.order);
  for (const id of messages.keys()) if (!ids.has(id)) messages.delete(id);
  if (packet.order.some(id => !messages.has(id))) throw new Error("Transcript contains a missing message");
  const sameOrder = !packet.reset && previous.order.length === packet.order.length
    && previous.order.every((id, index) => packet.order[index] === id);
  return {
    sequence: packet.sequence, conversationID: packet.conversationID,
    order: sameOrder ? previous.order : packet.order, messages,
    controls: packet.controls ?? previous.controls,
  };
}

export function safeLink(value: string): string | undefined {
  try {
    const url = new URL(value);
    if (["https:", "http:"].includes(url.protocol) && url.hostname || url.protocol === "mailto:") return url.href;
  } catch { /* Incomplete streamed links remain plain text. */ }
}
