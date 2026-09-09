import { generateClipPath, generatePath } from "@lisse/core/path";
import { createSvgEffects } from "@lisse/core";
import { useLayoutEffect, useRef, type CSSProperties } from "react";

const radius = 12;
const inset = 3;
const borderWidth = 1;
const copySize = 32;
const corners = { radius, smoothing: 0.65 };
const effects = { innerBorder: { width: borderWidth, color: "var(--code-panel-border)", opacity: 1 } };

export const codeBlockStyle = {
  "--code-panel-radius": `${radius}px`,
  "--code-copy-inset": `${inset}px`,
  "--code-copy-size": `${copySize}px`,
} as CSSProperties;

// Concentric corners include both the header padding and the panel's border.
export const codeCopyStyle: CSSProperties = {
  clipPath: generateClipPath(copySize, copySize, { ...corners, radius: radius - inset - borderWidth }),
  borderRadius: 0,
};

export function useCodeBlockCorners() {
  const container = useRef<HTMLDivElement>(null);
  const frame = useRef<HTMLDivElement>(null);
  const update = useRef(() => {});
  useLayoutEffect(() => {
    const element = container.current;
    const wrapper = frame.current;
    if (!element || !wrapper) return;
    // Lisse's border overlay must be a sibling of the clipped content. Putting
    // it inside overflow:hidden clips off the straight edges at the padding box.
    const border = createSvgEffects(wrapper, element);
    let previousWidth = 0, previousHeight = 0;
    const sync = () => {
      const { width, height } = element.getBoundingClientRect();
      if (!width || !height || width === previousWidth && height === previousHeight) return;
      previousWidth = width; previousHeight = height;
      const path = generatePath(width, height, corners);
      element.style.clipPath = `path("${path}")`;
      element.style.borderRadius = "0";
      element.style.borderColor = "transparent";
      border.update(corners, effects, width, height);
    };
    update.current = sync;
    const observer = new ResizeObserver(sync);
    observer.observe(element);
    return () => { observer.disconnect(); border.destroy(); update.current = () => {}; };
  }, []);
  // WebKit can suspend ResizeObserver/rAF while hidden. Update after a React
  // commit too, so streaming growth is never cropped by an older, shorter path.
  useLayoutEffect(() => update.current());
  return { container, frame };
}
