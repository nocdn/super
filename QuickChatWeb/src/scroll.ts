import { useLayoutEffect, useRef } from "react";

function isRubberBanding(viewport: HTMLElement) {
  const maximum = Math.max(0, viewport.scrollHeight - viewport.clientHeight);
  return viewport.scrollTop < -1 || viewport.scrollTop > maximum + 1;
}

export function scrollFadeProgress(offset: number, maximum: number, range = 48) {
  if (maximum <= 0) return [0, 0] as const;
  const position = Math.min(maximum, Math.max(0, offset));
  return [Math.min(position / range, 1), Math.min((maximum - position) / range, 1)] as const;
}

export function updateFade(element: HTMLElement, horizontal = false) {
  if (typeof CSS !== "undefined" && CSS.supports("animation-timeline: scroll()")) return;
  const offset = horizontal ? element.scrollLeft : element.scrollTop;
  const maximum = horizontal ? element.scrollWidth - element.clientWidth : element.scrollHeight - element.clientHeight;
  const [start, end] = scrollFadeProgress(offset, maximum);
  element.style.setProperty(horizontal ? "--fade-left" : "--fade-top", String(start));
  element.style.setProperty(horizontal ? "--fade-right" : "--fade-bottom", String(end));
}

// cubic-bezier(0.19, 1, 0.22, 1), solved by x so elapsed time maps to CSS easing.
export const submissionScrollDuration = 450;
export const submissionScrollInset = 8;

export function submissionScrollProgress(progress: number) {
  const x = Math.min(1, Math.max(0, progress));
  if (x === 0 || x === 1) return x;
  let low = 0, high = 1;
  for (let index = 0; index < 12; index++) {
    const time = (low + high) / 2;
    const inverse = 1 - time;
    const curveX = 3 * inverse * inverse * time * .19
      + 3 * inverse * time * time * .22 + time * time * time;
    if (curveX < x) low = time; else high = time;
  }
  const time = (low + high) / 2;
  const inverse = 1 - time;
  return 3 * inverse * inverse * time + 3 * inverse * time * time + time * time * time;
}

export function useTranscriptScroll(
  conversationID: string,
  bottomGeneration: number,
  focusGeneration: number,
  hidden: boolean,
  generating: boolean,
) {
  const scroller = useRef<HTMLDivElement>(null);
  const content = useRef<HTMLDivElement>(null);
  const pinned = useRef(true);
  const anchor = useRef<{ element: HTMLElement; top: number } | null>(null);
  const responseUser = useRef<HTMLElement | null>(null);
  const responseRoom = useRef(0);
  const generatingNow = useRef(generating);
  generatingNow.current = generating;
  const previousConversation = useRef("");
  const previousBottom = useRef(-1);
  const previousGenerating = useRef(generating);
  const interactingUntil = useRef(0);
  const startSubmissionScroll = useRef<(finished?: boolean) => void>(() => {});
  const finishResponseRoom = useRef(() => {});
  const clearResponseRoom = useRef(() => {});

  useLayoutEffect(() => {
    const viewport = scroller.current;
    const inner = content.current;
    if (!viewport || !inner) return;
    let scheduled = false;
    let layoutPending = false;
    let disposed = false;
    let animationFrame = 0;
    let animationTimer: ReturnType<typeof setTimeout> | undefined;
    let animatingSubmission = false;
    let scrollEnd: ReturnType<typeof setTimeout>;
    const setResponseRoom = (height: number) => {
      const next = Math.max(0, height);
      if (Math.abs(responseRoom.current - next) <= .5) return;
      responseRoom.current = next;
      inner.style.setProperty("--response-room", `${next}px`);
    };
    const responseTarget = (includeFinished = false) => {
      const user = responseUser.current;
      if ((!generatingNow.current && !includeFinished) || !user?.isConnected) return undefined;
      const paddingTop = parseFloat(getComputedStyle(inner).paddingTop) || 0;
      const target = Math.max(0, viewport.scrollTop + user.getBoundingClientRect().top
        - viewport.getBoundingClientRect().top - paddingTop - submissionScrollInset);
      const maximumWithoutRoom = Math.max(0, viewport.scrollHeight - viewport.clientHeight - responseRoom.current);
      setResponseRoom(Math.max(0, target - maximumWithoutRoom));
      return target;
    };
    const cancelSubmissionAnimation = () => {
      animatingSubmission = false;
      cancelAnimationFrame(animationFrame);
      if (animationTimer) clearTimeout(animationTimer);
      animationFrame = 0;
      animationTimer = undefined;
    };
    const animateSubmission = (target: number) => {
      cancelSubmissionAnimation();
      const start = viewport.scrollTop;
      const finish = () => {
        if (!animatingSubmission) return;
        cancelSubmissionAnimation();
        viewport.scrollTop = target;
        pinned.current = true;
        layout();
      };
      if (Math.abs(target - start) <= .5 || document.visibilityState === "hidden"
          || matchMedia("(prefers-reduced-motion: reduce)").matches) {
        viewport.scrollTop = target;
        pinned.current = true;
        layout();
        return;
      }
      const startedAt = performance.now();
      animatingSubmission = true;
      const tick = (now: number) => {
        if (!animatingSubmission) return;
        const progress = Math.min(1, (now - startedAt) / submissionScrollDuration);
        viewport.scrollTop = start + (target - start) * submissionScrollProgress(progress);
        if (progress < 1) animationFrame = requestAnimationFrame(tick); else finish();
      };
      animationFrame = requestAnimationFrame(tick);
      // Hidden WebViews can suspend animation frames; settle before their next paint.
      animationTimer = setTimeout(finish, submissionScrollDuration + 80);
    };
    startSubmissionScroll.current = (finished = false) => {
      cancelSubmissionAnimation();
      setResponseRoom(0);
      responseUser.current = [...inner.querySelectorAll<HTMLElement>(".message.user")].at(-1) ?? null;
      anchor.current = null;
      interactingUntil.current = 0;
      pinned.current = true;
      const target = responseTarget(finished);
      if (finished) responseUser.current = null;
      if (target !== undefined) animateSubmission(target);
    };
    finishResponseRoom.current = () => {
      responseTarget(true);
      responseUser.current = null;
    };
    clearResponseRoom.current = () => {
      cancelSubmissionAnimation();
      responseUser.current = null;
      setResponseRoom(0);
    };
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
      if (animatingSubmission) {
        updateFade(viewport);
        return;
      }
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
      cancelSubmissionAnimation();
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
        responseTarget();
        if (animatingSubmission) return;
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
      disposed = true; cancelSubmissionAnimation(); resize.disconnect(); mutations.disconnect(); clearTimeout(scrollEnd);
      inner.style.removeProperty("--response-room");
      startSubmissionScroll.current = () => {};
      finishResponseRoom.current = () => {};
      clearResponseRoom.current = () => {};
      viewport.removeEventListener("scroll", onScroll); viewport.removeEventListener("wheel", onWheel);
    };
  }, []);

  useLayoutEffect(() => {
    const viewport = scroller.current;
    if (!viewport) return;
    const conversationChanged = conversationID !== previousConversation.current;
    const bottomChanged = bottomGeneration !== previousBottom.current;
    const destinationChanged = conversationChanged || bottomChanged;
    const submissionChanged = bottomChanged && !conversationChanged;
    const generationFinished = previousGenerating.current && !generating;
    previousGenerating.current = generating;
    if (generationFinished) finishResponseRoom.current();
    if (destinationChanged) {
      pinned.current = true;
      anchor.current = null;
      interactingUntil.current = 0;
      previousConversation.current = conversationID;
      previousBottom.current = bottomGeneration;
      if (generating || submissionChanged) {
        startSubmissionScroll.current(!generating);
      } else {
        clearResponseRoom.current();
        if (!hidden) viewport.scrollTop = viewport.scrollHeight;
      }
    } else if (!hidden && !generationFinished && pinned.current) {
      viewport.scrollTop = viewport.scrollHeight;
    }
    updateFade(viewport);
  }, [conversationID, bottomGeneration, focusGeneration, hidden, generating]);
  return { scroller, content };
}
