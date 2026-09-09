import { useLayoutEffect, useRef } from "react";

function isRubberBanding(viewport: HTMLElement) {
  const maximum = Math.max(0, viewport.scrollHeight - viewport.clientHeight);
  return viewport.scrollTop < -1 || viewport.scrollTop > maximum + 1;
}

export function updateFade(element: HTMLElement, horizontal = false) {
  const offset = horizontal ? element.scrollLeft : element.scrollTop;
  const maximum = horizontal ? element.scrollWidth - element.clientWidth : element.scrollHeight - element.clientHeight;
  element.style.setProperty("--fade-start", String(1 - Math.min(1, Math.max(0, offset / 96))));
  element.style.setProperty("--fade-end", String(1 - Math.min(1, Math.max(0, (maximum - offset) / 96))));
}

export function useTranscriptScroll(conversationID: string, bottomGeneration: number, focusGeneration: number, hidden: boolean) {
  const scroller = useRef<HTMLDivElement>(null);
  const content = useRef<HTMLDivElement>(null);
  const pinned = useRef(true);
  const anchor = useRef<{ element: HTMLElement; top: number } | null>(null);
  const previousConversation = useRef("");
  const previousBottom = useRef(-1);
  const interactingUntil = useRef(0);

  useLayoutEffect(() => {
    const viewport = scroller.current;
    const inner = content.current;
    if (!viewport || !inner) return;
    let scheduled = false;
    let layoutPending = false;
    let disposed = false;
    let scrollEnd: ReturnType<typeof setTimeout>;
    const rememberAnchor = () => {
      const top = viewport.getBoundingClientRect().top;
      const element = [...inner.querySelectorAll<HTMLElement>("[data-message-id]")]
        .find(node => node.getBoundingClientRect().bottom > top + 1);
      anchor.current = element ? { element, top: element.getBoundingClientRect().top - top } : null;
    };
    const settle = () => {
      interactingUntil.current = 0;
      if (layoutPending) layout();
      updateFade(viewport);
      viewport.classList.remove("scrolling");
      if (!isRubberBanding(viewport)) rememberAnchor();
    };
    const onScroll = () => {
      // Elastic offsets are visual feedback, not a new logical reading position.
      if (!isRubberBanding(viewport)) {
        const distance = viewport.scrollHeight - viewport.clientHeight - viewport.scrollTop;
        pinned.current = distance <= 24;
        rememberAnchor();
      }
      clearTimeout(scrollEnd);
      viewport.classList.add("scrolling");
      scrollEnd = setTimeout(settle, 140);
    };
    const onWheel = (event: WheelEvent) => {
      if (Math.abs(event.deltaY) <= Math.abs(event.deltaX)) return;
      interactingUntil.current = performance.now() + 120;
      if (event.deltaY < 0) pinned.current = false;
      clearTimeout(scrollEnd);
      scrollEnd = setTimeout(settle, 140);
    };
    const layout = () => {
      layoutPending = true;
      if (scheduled) return;
      scheduled = true;
      queueMicrotask(() => {
        scheduled = false;
        if (disposed) return;
        if (!viewport.clientHeight) return;
        // Writing scrollTop during WebKit's spring return cancels its bounce.
        if (isRubberBanding(viewport) || performance.now() <= interactingUntil.current) return;
        layoutPending = false;
        if (pinned.current) {
          const bottom = Math.max(0, viewport.scrollHeight - viewport.clientHeight);
          if (Math.abs(viewport.scrollTop - bottom) > .5) viewport.scrollTop = bottom;
        } else if (anchor.current?.element.isConnected) {
          const delta = anchor.current.element.getBoundingClientRect().top - viewport.getBoundingClientRect().top - anchor.current.top;
          if (Math.abs(delta) > .5) viewport.scrollTop += delta;
        }
        updateFade(viewport);
      });
    };
    const resize = new ResizeObserver(layout);
    // WebKit suspends animation frames/resize delivery while the panel is
    // hidden. DOM mutations still coalesce, so completion is ready on reopen.
    const mutations = new MutationObserver(layout);
    mutations.observe(inner, { childList: true, characterData: true, subtree: true });
    resize.observe(inner);
    resize.observe(viewport);
    viewport.addEventListener("scroll", onScroll, { passive: true });
    viewport.addEventListener("wheel", onWheel, { passive: true });
    return () => {
      disposed = true; resize.disconnect(); mutations.disconnect(); clearTimeout(scrollEnd);
      viewport.removeEventListener("scroll", onScroll); viewport.removeEventListener("wheel", onWheel);
    };
  }, []);

  useLayoutEffect(() => {
    const viewport = scroller.current;
    if (!viewport) return;
    if (conversationID !== previousConversation.current || bottomGeneration !== previousBottom.current) {
      pinned.current = true;
      anchor.current = null;
      interactingUntil.current = 0;
      previousConversation.current = conversationID;
      previousBottom.current = bottomGeneration;
    }
    if (!hidden && pinned.current) viewport.scrollTop = viewport.scrollHeight;
    updateFade(viewport);
  }, [conversationID, bottomGeneration, focusGeneration, hidden]);
  return { scroller, content };
}
