import { createContext, memo, useCallback, useContext, useEffect, useLayoutEffect, useRef, useState,
  type CSSProperties, type KeyboardEvent, type MouseEvent, type ReactNode } from "react";
import { createPortal } from "react-dom";
import Scritto from "@scritto/react";
import type { Attachment, Controls, Message, Option } from "./protocol";
import { safeLink } from "./protocol";
import { conversationReceivedAt, currentState, request, send, useChat } from "./store";
import { CopyFeedbackIcon, Icon, Spinner } from "./icons";
import { Markdown } from "./Markdown";
import { plainReasoning } from "./reasoning-text";
import { updateFade, useTranscriptScroll } from "./scroll";
import { ChainOfThought, ChainOfThoughtContent, ChainOfThoughtHeader, ChainOfThoughtStep } from "./ChainOfThought";

type PopoverKind = { kind: "model" | "search" } | { kind: "info" | "sources"; id: string };
type PopoverState = PopoverKind & { anchor: HTMLElement };
const Popovers = createContext<(kind: PopoverKind, anchor: HTMLElement) => void>(() => {});

function usePresence(visible: boolean, duration = 180) {
  const [present, setPresent] = useState(visible);
  useEffect(() => {
    if (visible) { setPresent(true); return; }
    const timer = setTimeout(() => setPresent(false), duration);
    return () => clearTimeout(timer);
  }, [visible, duration]);
  return present || visible;
}

export function App() {
  const controls = useChat(state => state.controls);
  const conversationID = useChat(state => state.conversationID);
  const [popover, setPopover] = useState<PopoverState | null>(null);
  const openPopover = useCallback((kind: PopoverKind, anchor: HTMLElement) => {
    setPopover(old => old?.anchor === anchor && old.kind === kind.kind ? null : { ...kind, anchor });
  }, []);
  useEffect(() => { send({ type: "ready" }); }, []);
  useEffect(() => { setPopover(null); }, [controls?.dismissalGeneration, controls?.isShowingHistory, conversationID]);
  useEffect(() => { if (!controls?.searchVisible) setPopover(old => old?.kind === "search" ? null : old); }, [controls?.searchVisible]);
  useLayoutEffect(() => {
    if (!controls) return;
    const selector = controls.isShowingHistory ? "#history-search" : controls.editingID ? ".message-editor" : "#composer-input";
    document.querySelector<HTMLTextAreaElement | HTMLInputElement>(selector)?.focus({ preventScroll: true });
  }, [controls?.focusGeneration, controls?.isShowingHistory, controls?.editingID]);
  useEffect(() => {
    const onKey = (event: globalThis.KeyboardEvent) => {
      if (event.defaultPrevented || event.isComposing || event.keyCode === 229) return;
      if (event.key === "Escape") {
        event.preventDefault();
        if (popover) setPopover(null); else send({ type: "escape" });
      } else if (event.metaKey && !event.altKey && !event.ctrlKey && !event.shiftKey) {
        const type = ({ n: "newChat", h: "history", ",": "settings" } as Record<string, string>)[event.key.toLowerCase()];
        if (type) { event.preventDefault(); send({ type }); }
        else if (event.key === "z" && controls?.isShowingHistory && controls.canUndoDelete) {
          event.preventDefault(); send({ type: "undoDelete" });
        }
      }
    };
    document.addEventListener("keydown", onKey);
    return () => document.removeEventListener("keydown", onKey);
  }, [popover, controls?.isShowingHistory, controls?.canUndoDelete]);
  const historyPresent = usePresence(controls?.isShowingHistory ?? false, 80);
  if (!controls) return <main className="quick-chat" aria-label="Quick Chat" />;
  return <Popovers.Provider value={openPopover}>
    <main className="quick-chat" aria-label="Quick Chat">
      <div className={`chat-surface ${controls.isShowingHistory ? "covered" : ""}`} inert={controls.isShowingHistory} aria-hidden={controls.isShowingHistory}>
        <Transcript conversationID={conversationID} bottomGeneration={controls.bottomGeneration} focusGeneration={controls.focusGeneration}
          hidden={controls.isShowingHistory} generating={controls.generating}
          autoCollapse={controls.autoCollapse} alwaysCollapse={controls.alwaysCollapse} />
        <Composer controls={controls} />
      </div>
      {historyPresent && <History controls={controls} />}
      {popover && <Popover state={popover} controls={controls} close={() => setPopover(null)} />}
    </main>
  </Popovers.Provider>;
}

const Transcript = memo(function Transcript({ conversationID, bottomGeneration, focusGeneration, hidden, generating, autoCollapse, alwaysCollapse }: {
  conversationID: string; bottomGeneration: number; focusGeneration: number; hidden: boolean; generating: boolean;
  autoCollapse: boolean; alwaysCollapse: boolean;
}) {
  const order = useChat(state => state.order);
  const { scroller, content } = useTranscriptScroll(conversationID, bottomGeneration, focusGeneration, hidden, generating);
  useLayoutEffect(() => {
    let frame = requestAnimationFrame(() => {
      frame = requestAnimationFrame(() => send({ type: "rendered", milliseconds: performance.now() - conversationReceivedAt }));
    });
    return () => cancelAnimationFrame(frame);
  }, [conversationID]);
  return <div className="transcript scroll-fade" id="transcript" ref={scroller} aria-label="Conversation" tabIndex={0}>
    <div className="transcript-content" ref={content}>
      <Notice />
      {order.map(id => <MessageRow key={id} id={id} autoCollapse={autoCollapse} alwaysCollapse={alwaysCollapse} />)}
    </div>
  </div>;
});

function Notice() {
  const notice = useChat(state => state.controls?.notice ?? false);
  const initializing = useChat(state => state.controls?.initializing ?? false);
  const empty = useChat(state => state.order.length === 0);
  const provider = useChat(state => state.controls?.providers.find(option => option.id === state.controls?.provider)?.title);
  const visible = notice || initializing && empty;
  const present = usePresence(visible);
  return present ? <div className={`notice ${visible ? "visible" : ""}`} role="status">
    {initializing && !notice ? <><Spinner small />{provider} is still initialising</> : "New chat started"}
  </div> : null;
}

const MessageRow = memo(function MessageRow({ id, autoCollapse, alwaysCollapse }: { id: string; autoCollapse: boolean; alwaysCollapse: boolean }) {
  const message = useChat(state => state.messages.get(id));
  if (!message || message.role === "system") return null;
  return <article className={`message ${message.role}`} data-message-id={id} aria-label={`${message.role} message`}>
    {message.role === "user" ? <UserMessage message={message} /> : <>
      <div className="assistant-body">
        <ActivityPanel message={message} autoCollapse={autoCollapse} alwaysCollapse={alwaysCollapse} />
        {message.content && (message.isError ? <div className="message-error">{message.content}</div>
          : <Markdown messageID={message.id} text={message.content} streaming={message.isStreaming} restored={message.restored} />)}
      </div>
      {!message.isStreaming && message.content && <AssistantActions message={message} />}
    </>}
  </article>;
});

function UserMessage({ message }: { message: Message }) {
  const editing = useChat(state => state.controls?.editingID === message.id);
  const hasEarlierMessage = useChat(state => {
    const index = state.order.indexOf(message.id);
    return index > 0 && state.order.slice(0, index).some(id => {
      const role = state.messages.get(id)?.role;
      return role === "user" || role === "assistant";
    });
  });
  const editFiles = useChat(state => state.controls?.editedAttachments);
  const converting = useChat(state => state.controls?.editedConverting);
  const canSubmit = useChat(state => state.controls?.canSubmitEdit ?? false);
  const bubble = useRef<HTMLDivElement>(null);
  const minimumSize = useRef({ width: 0, height: 0 });
  const [entering, setEntering] = useState(!message.restored && hasEarlierMessage);
  useEffect(() => {
    if (!entering) return;
    // Hidden WebViews can suspend animationend; release the transform layer
    // before the next paint after the 450ms submission scroll finishes.
    const timer = setTimeout(() => setEntering(false), 470);
    return () => clearTimeout(timer);
  }, [entering]);
  const edit = () => {
    const rect = bubble.current?.getBoundingClientRect();
    if (rect) minimumSize.current = { width: rect.width, height: rect.height };
    send({ type: "beginEdit", id: message.id });
  };
  const submit = () => {
    const text = document.querySelector<HTMLTextAreaElement>(".message-editor")?.value ?? "";
    send({ type: "submitEdit", id: message.id, text });
  };
  const files = editing ? editFiles ?? [] : message.attachments;
  const attachmentsPresent = usePresence(files.length > 0, 300);
  return <div className={`user-stack ${editing ? "editing" : ""} ${entering ? "entering" : ""}`}
    onAnimationEnd={event => {
      if (event.animationName === "user-message-enter" && event.target === event.currentTarget) setEntering(false);
    }}>
    {attachmentsPresent && <Attachments attachments={files} converting={editing ? converting : undefined} placement="message" removable={editing} />}
    <div className="user-content">
      <div className={`user-actions ${editing ? "editing" : ""}`}>
        {editing ? <>
          <Action name="check" label="Submit edited message" onClick={submit} disabled={!canSubmit} className={!canSubmit ? "unavailable" : ""} />
          <Action name="close" label="Discard message changes" onClick={() => send({ type: "cancelEdit" })} />
        </> : <>
          <Action name="edit" label="Edit message" onClick={edit} />
          {message.content && <CopyAction id={message.id} label="Copy message" copiedLabel="Copied message" />}
        </>}
      </div>
      {(message.content || editing) && <div ref={bubble} className={`user-bubble ${editing ? "editing" : ""}`}>
        {editing ? <MessageEditor id={message.id} initialText={message.content} minimumSize={minimumSize.current} /> : message.content}
      </div>}
    </div>
  </div>;
}

function MessageEditor({ id, initialText, minimumSize }: { id: string; initialText: string; minimumSize: { width: number; height: number } }) {
  const [text, setText] = useState(initialText);
  return <div className="edit-grid" style={{ minWidth: minimumSize.width, minHeight: minimumSize.height }}>
    <div aria-hidden="true" className="edit-mirror">{text || " "}{text.endsWith("\n") ? " " : ""}</div>
    <textarea className="message-editor" aria-label="Edit message" value={text} rows={1} cols={1} spellCheck={false}
      onChange={event => { setText(event.target.value); send({ type: "editText", id, text: event.target.value }); }}
      onKeyDown={event => {
        if (event.nativeEvent.isComposing || event.keyCode === 229) return;
        if (event.key === "Enter" && !event.shiftKey && !event.altKey && !event.ctrlKey) {
          event.preventDefault(); send({ type: "submitEdit", id, text });
        }
      }} />
  </div>;
}

function Action({ name, label, onClick, disabled, className = "" }: {
  name: string; label: string; onClick: (event: MouseEvent<HTMLButtonElement>) => void; disabled?: boolean; className?: string;
}) {
  return <button type="button" className={`action ${className}`} data-icon={name} title={label} aria-label={label} onClick={onClick} disabled={disabled}><Icon name={name} /></button>;
}

function CopyAction({ id, label, copiedLabel }: { id: string; label: string; copiedLabel: string }) {
  const [copied, setCopied] = useState(false);
  useEffect(() => {
    if (!copied) return;
    const timer = setTimeout(() => setCopied(false), 1500);
    return () => clearTimeout(timer);
  }, [copied]);
  const copy = async () => {
    try {
      await request({ type: "copy", id });
      setCopied(true);
    } catch { /* Native rejected stale, empty, or streaming content. */ }
  };
  const currentLabel = copied ? copiedLabel : label;
  return <button type="button" className="action copy-action" data-icon="copy" data-copied={copied || undefined}
    title={currentLabel} aria-label={currentLabel} onClick={copy}>
    <CopyFeedbackIcon copied={copied} variant="message" />
  </button>;
}

function AssistantActions({ message }: { message: Message }) {
  const open = useContext(Popovers);
  const [entering, setEntering] = useState(!message.restored);
  useEffect(() => {
    if (!entering || message.restored) return;
    // Release the animated filter layer even if a hidden WebView suspends
    // animationend: 180ms animation + 200ms maximum stagger, with a small buffer.
    const timer = setTimeout(() => setEntering(false), 400);
    return () => clearTimeout(timer);
  }, [entering, message.restored]);
  const searched = message.activities.some(activity => activity.kind === "search" || activity.kind === "readPages");
  return <div className={`assistant-actions ${message.restored ? "restored" : entering ? "entering" : ""}`}
    onAnimationEnd={event => {
      if (event.animationName === "action-enter" && event.target === event.currentTarget.lastElementChild) setEntering(false);
    }}>
    <CopyAction id={message.id} label="Copy" copiedLabel="Copied" />
    <Action name="branch" label="Branch" onClick={() => send({ type: "branch", id: message.id })} />
    {searched && <Action name="sources" label="Search" onClick={event => open({ kind: "sources", id: message.id }, event.currentTarget)} />}
    <Action name="regenerate" label="Regenerate" onClick={() => send({ type: "regenerate", id: message.id })} />
    <Action name="info" label="Message info" onClick={event => open({ kind: "info", id: message.id }, event.currentTarget)} />
  </div>;
}

function ActivityPanel({ message, autoCollapse, alwaysCollapse }: { message: Message; autoCollapse: boolean; alwaysCollapse: boolean }) {
  const [override, setOverride] = useState<boolean>();
  const [now, setNow] = useState(Date.now);
  const finished = message.workEndedAt !== undefined || !message.isStreaming;
  const previousFinished = useRef(finished);
  useEffect(() => {
    if (finished) return;
    const timer = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(timer);
  }, [finished]);
  useEffect(() => {
    if (finished && !previousFinished.current && (autoCollapse || alwaysCollapse)) setOverride(false);
    previousFinished.current = finished;
  }, [finished, autoCollapse, alwaysCollapse]);
  useEffect(() => {
    if (alwaysCollapse && (finished || message.activities.length > 0)) setOverride(false);
  }, [alwaysCollapse, finished, message.activities.length]);
  if (message.workStartedAt === undefined && !message.isStreaming && !message.activities.length) return null;
  const expanded = override ?? (!finished && !message.activities.length || !alwaysCollapse && (!finished || !autoCollapse));
  const active = message.activities.findLast(activity => activity.status === "active") ?? message.activities.at(-1);
  const phase = active ? ({ reasoning: "Reasoning", search: "Searching", readPages: "Reading" }[active.kind]) : "Preparing";
  const endedAt = message.isError ? message.timestamp : message.workEndedAt ?? (finished ? message.timestamp : now);
  const seconds = Math.floor(Math.max(0, (endedAt - (message.workStartedAt ?? message.timestamp)) / 1000));
  const label = `${message.isError ? "Errored in" : finished ? "Answered in" : `${phase} for`} ${seconds}s`;
  return <ChainOfThought className={`activity-panel ${message.content ? "has-response" : ""}`} open={expanded} onOpenChange={setOverride}>
    <ChainOfThoughtHeader aria-label={label}>
      <span className="activity-header-icon"><Icon name="brain" /></span>
      <Scritto className="activity-text" value={label} />
      <span className={`disclosure ${expanded ? "expanded" : ""}`}><Icon name="chevron" /></span>
    </ChainOfThoughtHeader>
    <ChainOfThoughtContent><div className="activity-steps">
      {!message.activities.length ? <div className="activity-placeholder">{finished ? <Icon name={message.isError ? "warning" : "completed"} /> : <Spinner />}<Scritto value={message.isError ? "Response failed" : finished ? "Response prepared" : "Preparing"} /></div>
        : message.activities.map((activity, index) => <ChainOfThoughtStep key={activity.id}
          status={activity.status === "completed" ? "complete" : activity.status === "cancelled" ? "pending" : activity.status}
          connected={index < message.activities.length - 1}
          icon={<Icon name={activity.status === "failed" ? "warning" : ({ reasoning: "brain", search: "search", readPages: "read" }[activity.kind])} />}
          label={<>{activity.title}{activity.status === "active" && <Spinner small />}</>}>
            {activity.kind === "reasoning" && activity.content && <div className="reasoning-content">{plainReasoning(activity.content)}</div>}
            {!!activity.details.length && <div className="badges">{activity.details.map((detail, index) => {
              const url = safeLink(detail);
              return url ? <button key={index} className="badge" title={url} onClick={event => send({ type: "openLink", value: url, command: event.metaKey })}>{new URL(url).hostname || detail}</button>
                : <span key={index} className="badge" title={detail}>{detail}</span>;
            })}</div>}
        </ChainOfThoughtStep>)}
    </div></ChainOfThoughtContent>
  </ChainOfThought>;
}

function Attachments({ attachments, converting = [], placement, removable }: {
  attachments: Attachment[]; converting?: string[]; placement: "composer" | "message"; removable: boolean;
}) {
  const strip = useRef<HTMLDivElement>(null);
  const [items, setItems] = useState(() => attachments.map(attachment => ({ attachment, leaving: false })));
  const identity = attachments.map(file => `${file.id}:${file.filename}:${file.thumbnail}`).join("\n");
  useLayoutEffect(() => {
    const current = new Map(attachments.map(file => [file.id, file]));
    setItems(previous => {
      const existing = new Set(previous.map(item => item.attachment.id));
      return [...previous.map(item => ({ attachment: current.get(item.attachment.id) ?? item.attachment, leaving: !current.has(item.attachment.id) })),
        ...attachments.filter(file => !existing.has(file.id)).map(attachment => ({ attachment, leaving: false }))];
    });
    const timer = setTimeout(() => setItems(previous => previous.filter(item => !item.leaving)), 300);
    return () => clearTimeout(timer);
  }, [identity]);
  useLayoutEffect(() => { if (strip.current) updateFade(strip.current, true); }, [attachments]);
  return <div className={`attachments horizontal-fade ${placement} ${!attachments.length ? "empty" : ""}`} ref={strip} onScroll={event => updateFade(event.currentTarget, true)}>
    <div className="attachment-track">{items.map(({ attachment, leaving }, index) => <AttachmentTile key={attachment.id} attachment={attachment}
      converting={converting.includes(attachment.id)} placement={placement} removable={removable && !leaving} index={index} leaving={leaving} />)}</div>
  </div>;
}

function AttachmentTile({ attachment, converting, placement, removable, index, leaving }: {
  attachment: Attachment; converting: boolean; placement: string; removable: boolean; index: number; leaving: boolean;
}) {
  const [failed, setFailed] = useState(false);
  const [loaded, setLoaded] = useState(false);
  useEffect(() => { setFailed(false); setLoaded(false); }, [attachment.thumbnail]);
  const remove = () => send({ type: "removeAttachment", id: attachment.id, editing: placement === "message" });
  return <div className={`attachment-wrap ${removable ? "removable" : ""} ${leaving ? "leaving" : ""}`} style={{ "--stagger": `${Math.min(index, 10) * 50}ms` } as CSSProperties}
    title={converting ? `Converting ${attachment.filename}…` : attachment.filename}
    onAuxClick={event => { if (event.button === 1 && removable) { event.preventDefault(); remove(); } }}>
    <div className="attachment-tile" aria-label={attachment.filename}>
      {attachment.isImage ? <>
        {!failed && <img src={attachment.thumbnail} alt={attachment.filename} decoding="async" loading="lazy" onLoad={() => setLoaded(true)} onError={() => setFailed(true)} />}
        {failed ? <Icon name="photo" /> : !loaded && !converting && <Spinner small />}
      </> : <div className="file-tile"><span>{attachment.displayName}</span><small>{attachment.displayExtension}</small></div>}
      {converting && <div className="conversion"><Spinner /></div>}
    </div>
    {removable && <button className="attachment-remove" aria-label={`Remove ${attachment.filename}`} onClick={remove}><Icon name="close" /></button>}
  </div>;
}

function Composer({ controls }: { controls: Controls }) {
  const [text, setText] = useState(controls.draft);
  const input = useRef<HTMLTextAreaElement>(null);
  const composing = useRef(false);
  const inputRevision = useRef(controls.draftAcknowledgement);
  const appliedDraftRevision = useRef(controls.draftRevision);
  const attachmentsPresent = usePresence(controls.attachments.length > 0, 300);
  const open = useContext(Popovers);
  useLayoutEffect(() => {
    // A delayed clear/recall acknowledgement must not erase text typed after
    // Enter. Wait for the native model to acknowledge those newer input events.
    if (controls.draftRevision !== appliedDraftRevision.current && controls.draftAcknowledgement >= inputRevision.current) {
      appliedDraftRevision.current = controls.draftRevision;
      setText(controls.draft);
    }
  }, [controls.draftRevision, controls.draftAcknowledgement]);
  useLayoutEffect(() => {
    const area = input.current;
    if (!area) return;
    const resize = () => { area.style.height = "26px"; area.style.height = `${Math.max(26, Math.min(77, area.scrollHeight))}px`; };
    resize();
    const observer = new ResizeObserver(() => { if (area.clientWidth !== width) { width = area.clientWidth; resize(); } });
    let width = area.clientWidth;
    observer.observe(area);
    return () => observer.disconnect();
  }, [text]);
  const hasContent = !!text.trim() || controls.attachments.length > 0;
  const queued = controls.sendMode === "queued" && text === controls.draft;
  const mode = queued ? "queued" : controls.generating && !hasContent ? "stop" : "send";
  const enabled = !controls.initializing && (mode !== "send" || hasContent && !controls.converting.length);
  const help = mode === "queued" ? "Queued — edit or Esc to cancel" : mode === "stop" ? "Stop" : controls.converting.length ? "Converting attachments…" : "Send";
  const submit = (command = false) => {
    if (composing.current) {
      input.current?.blur();
      requestAnimationFrame(() => send({ type: "submit", text: input.current?.value ?? text, command, revision: inputRevision.current }));
    } else send({ type: "submit", text: input.current?.value ?? text, command, revision: inputRevision.current });
  };
  const onKey = (event: KeyboardEvent<HTMLTextAreaElement>) => {
    if (event.nativeEvent.isComposing || event.keyCode === 229) return;
    const plain = !event.shiftKey && !event.altKey && !event.ctrlKey && !event.metaKey;
    const area = event.currentTarget;
    if (event.key === "Enter" && !event.shiftKey && !event.altKey && !event.ctrlKey) {
      event.preventDefault(); submit(event.metaKey);
    } else if (plain && area.selectionStart === area.selectionEnd) {
      if (event.key === "ArrowUp" && (area.selectionStart === 0 || controls.promptHistoryActive && area.selectionEnd === text.length)) {
        event.preventDefault(); send({ type: "previousPrompt" });
      } else if (event.key === "ArrowDown" && controls.promptHistoryActive && area.selectionEnd === text.length) {
        event.preventDefault(); send({ type: "nextPrompt" });
      }
    }
  };
  return <div className="composer-region">
    {controls.attachmentError && <div className="attachment-error" role="alert">{controls.attachmentError}</div>}
    <div className={`composer ${attachmentsPresent ? "has-attachments" : ""}`}>
      {attachmentsPresent && <Attachments attachments={controls.attachments} converting={controls.converting} placement="composer" removable />}
      <div className="composer-row">
        <button className="attach-button" title="Add files" aria-label="Add files" onClick={() => send({ type: "attach" })}><Icon name="plus" /></button>
        <textarea id="composer-input" ref={input} aria-label="Message" placeholder="Message" value={text} rows={1} spellCheck={false}
          onCompositionStart={() => { composing.current = true; }} onCompositionEnd={() => { composing.current = false; }}
          onChange={event => { setText(event.target.value); send({ type: "draft", text: event.target.value, revision: ++inputRevision.current }); }} onKeyDown={onKey} />
        <div className="composer-trailing">
          <div className="model-control">
            <button className={`search-indicator ${controls.searchVisible ? "visible" : ""}`} aria-label="Search tool enabled"
              aria-hidden={!controls.searchVisible} tabIndex={controls.searchVisible ? 0 : -1}
              onMouseEnter={event => { if (controls.searchVisible) open({ kind: "search" }, event.currentTarget); }}
              onClick={event => open({ kind: "search" }, event.currentTarget)}><Icon name="globe" /></button>
            <button className="model-button" title="Provider, model, and reasoning effort" aria-label="Chat model settings"
              onClick={event => open({ kind: "model" }, event.currentTarget)}>
              <span key={controls.effort} className="phase-label">{controls.efforts.find(option => option.id === controls.effort)?.title ?? controls.effort}</span>
            </button>
          </div>
          <button className={`send-button ${!hasContent && mode === "send" || controls.converting.length ? "soft" : ""}`} disabled={!enabled}
            aria-label={help} title={help} onClick={() => submit()}>
            {(["send", "stop", "queued"] as const).map(icon => <span key={icon} className={`send-glyph ${mode === icon ? "active" : ""}`} aria-hidden="true">
              {icon === "queued" ? <Spinner small /> : <Icon name={icon} />}
            </span>)}
          </button>
        </div>
      </div>
    </div>
  </div>;
}

function History({ controls }: { controls: Controls }) {
  const [query, setQuery] = useState(controls.historySearch);
  const list = useRef<HTMLDivElement>(null);
  const lastPointer = useRef<string>("");
  const keyboardSelection = useRef(false);
  useEffect(() => { if (controls.isShowingHistory) setQuery(controls.historySearch); }, [controls.isShowingHistory]);
  useLayoutEffect(() => {
    if (list.current) updateFade(list.current);
    if (keyboardSelection.current) {
      list.current?.querySelector<HTMLElement>("[aria-selected=true]")?.scrollIntoView({ block: "nearest" });
      keyboardSelection.current = false;
    }
  }, [controls.selectedHistoryID, controls.history]);
  const onKey = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.nativeEvent.isComposing || event.keyCode === 229) return;
    if (event.key === "Enter") { event.preventDefault(); if (controls.selectedHistoryID) send({ type: "openHistory", id: controls.selectedHistoryID }); }
    else if (event.key === "Backspace" && !query && !event.altKey && !event.ctrlKey) {
      event.preventDefault(); if (controls.selectedHistoryID) send({ type: "deleteHistory", id: controls.selectedHistoryID });
    } else if (event.key === "ArrowUp" || event.key === "ArrowDown") {
      event.preventDefault();
      const direction = event.key === "ArrowUp" ? -1 : 1;
      const index = controls.history.findIndex(item => item.id === controls.selectedHistoryID);
      const next = event.metaKey && !event.altKey && !event.ctrlKey ? (direction < 0 ? 0 : controls.history.length - 1)
        : Math.max(0, Math.min(controls.history.length - 1, index + direction));
      const item = controls.history[next];
      if (item) { keyboardSelection.current = true; send({ type: "selectHistory", id: item.id }); }
    }
  };
  return <section className={`history-screen ${controls.isShowingHistory ? "visible" : ""}`} inert={!controls.isShowingHistory} aria-label="Chat history">
    <div className="history-search"><Icon name="search" /><input id="history-search" placeholder="Search chats…" aria-label="Search chats" value={query}
      role="combobox" aria-expanded="true" aria-controls="history-list" aria-activedescendant={controls.selectedHistoryID ? `history-${controls.selectedHistoryID}` : undefined}
      onChange={event => { setQuery(event.target.value); send({ type: "historySearch", text: event.target.value }); }} onKeyDown={onKey} /></div>
    <div id="history-list" className="history-list scroll-fade" role="listbox" ref={list} onScroll={event => updateFade(event.currentTarget)}>
      {controls.historyLoading ? <div className="history-empty"><Spinner small /></div> : controls.historyFailed ? <div className="history-empty">Chat history couldn’t be loaded</div>
        : !controls.history.length ? <div className="history-empty">{query ? "No matching chats" : "No chat history yet"}</div>
        : controls.history.map(item => <div key={item.id} id={`history-${item.id}`} role="option" aria-selected={controls.selectedHistoryID === item.id}
          className="history-row" onClick={() => send({ type: "openHistory", id: item.id })}
          onMouseMove={event => {
            const point = `${event.clientX},${event.clientY}`;
            if (point !== lastPointer.current) { lastPointer.current = point; if (item.id !== controls.selectedHistoryID) send({ type: "selectHistory", id: item.id }); }
          }}><div className="history-title">{item.title}</div><div className="history-subtitle">{item.subtitle}</div></div>)}
    </div>
  </section>;
}

function Popover({ state, controls, close }: { state: PopoverState; controls: Controls; close: () => void }) {
  const element = useRef<HTMLDivElement>(null);
  const [position, setPosition] = useState<CSSProperties>({ visibility: "hidden" });
  const [above, setAbove] = useState(true);
  useLayoutEffect(() => {
    const rect = state.anchor.getBoundingClientRect();
    const height = element.current?.offsetHeight ?? 80;
    const width = element.current?.offsetWidth ?? 190;
    const above = rect.top >= height + 12;
    const left = Math.max(10, Math.min(window.innerWidth - width - 10, rect.left + rect.width / 2 - width / 2));
    setAbove(above);
    setPosition({ left, "--arrow-x": `${Math.max(16, Math.min(width - 16, rect.left + rect.width / 2 - left))}px`,
      top: Math.max(10, Math.min(window.innerHeight - height - 10, above ? rect.top - height - 8 : rect.bottom + 8)) } as CSSProperties);
  }, [state, controls.model, controls.provider]);
  useEffect(() => {
    const outside = (event: globalThis.MouseEvent) => {
      if (!element.current?.contains(event.target as Node) && !state.anchor.contains(event.target as Node)) close();
    };
    const scroll = (event: Event) => { if (!element.current?.contains(event.target as Node)) close(); };
    const leaveTooltip = (event: globalThis.MouseEvent) => {
      if (state.kind === "search" && !state.anchor.contains(event.target as Node) && !element.current?.contains(event.target as Node)) close();
    };
    document.addEventListener("mousedown", outside);
    document.addEventListener("scroll", scroll, true);
    document.addEventListener("mousemove", leaveTooltip);
    return () => { document.removeEventListener("mousedown", outside); document.removeEventListener("scroll", scroll, true); document.removeEventListener("mousemove", leaveTooltip); };
  }, [state, close]);
  let content: ReactNode;
  const message = "id" in state ? currentState().messages.get(state.id) : undefined;
  if (state.kind === "search") content = "Search tool enabled";
  else if (state.kind === "model") content = <>
    <SelectRow label="Provider" options={controls.providers} value={controls.provider} action="provider" />
    <SelectRow label="Model" options={controls.models} value={controls.model} action="model" />
    <SelectRow label="Effort" options={controls.efforts} value={controls.effort} action="effort" />
  </>;
  else if (state.kind === "sources") content = <><h3>Sources</h3>{message?.sources.length ? <div className="sources-list">{message.sources.map(source =>
    <button key={source.url} title={source.url} onClick={event => { close(); send({ type: "openLink", value: source.url, command: event.metaKey }); }}>{source.title}</button>
  )}</div> : <p>No web sources were used for this response.</p>}</>;
  else content = <>
    <div className="detail-row"><span>Timestamp</span><span>{message ? new Date(message.timestamp).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", hour12: false }) : "—"}</span></div>
    {message?.metrics && <><div className="detail-row"><span>Tokens</span><span>{message.metrics.outputTokenCount}</span></div>
      <div className="detail-row"><span>Tok/s</span><span>{message.metrics.generationDuration ? Math.round(message.metrics.outputTokenCount / message.metrics.generationDuration) : "—"}</span></div></>}
  </>;
  return createPortal(<div ref={element} className={`popover popover-${state.kind} ${above ? "above" : "below"}`} role={state.kind === "search" ? "tooltip" : "dialog"}
    aria-label={state.kind === "model" ? "Chat model settings" : state.kind === "info" ? "Message info" : state.kind === "sources" ? "Sources" : "Search tool enabled"} style={position}>{content}</div>, document.body);
}

function SelectRow({ label, options, value, action }: { label: string; options: Option[]; value: string; action: string }) {
  return <label className="select-row"><span>{label}</span>{options.length ? <span className="select-control"><select aria-label={label} value={value}
    onChange={event => send({ type: action, value: event.target.value })}>{options.map(option => <option key={option.id} value={option.id}>{option.title}</option>)}</select></span>
    : <span>Unavailable</span>}</label>;
}
