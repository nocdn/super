import type { CSSProperties } from "react";
import { AnimatePresence, motion } from "motion/react";
import copy from "../../Super/Assets.xcassets/AssistantCopy.imageset/assistant-copy.svg";
import branch from "../../Super/Assets.xcassets/AssistantBranch.imageset/assistant-branch.svg";
import search from "../../Super/Assets.xcassets/AssistantSearch.imageset/assistant-search.svg";
import regenerate from "../../Super/Assets.xcassets/AssistantRotateLeft.imageset/assistant-rotate-left.svg";
import info from "../../Super/Assets.xcassets/AssistantInfo.imageset/assistant-info.svg";

const assets: Record<string, { url: string; width: number; height: number; scale: number; rotation?: number }> = {
  copy: { url: copy, width: 27, height: 26, scale: 1 },
  branch: { url: branch, width: 32, height: 32, scale: .97, rotation: 90 },
  sources: { url: search, width: 27, height: 27, scale: 1.055 },
  regenerate: { url: regenerate, width: 28, height: 28, scale: 1.08 },
  info: { url: info, width: 28, height: 28, scale: 1 },
};
export function Icon({ name }: { name: string }) {
  if (name === "completed") return <svg aria-hidden="true" className="prepared-icon" width="17" height="17" viewBox="0 0 24 24"
    fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round">
    {/* Lighter outline of the supplied Material symbol — https://github.com/google/material-design-icons/blob/master/LICENSE */}
    <circle cx="12" cy="12" r="9" />
    <path d="m7.75 12.35 2.85 2.85 5.65-5.65" />
  </svg>;
  const asset = assets[name];
  if (asset) return <span aria-hidden="true" className="asset-icon" style={{ width: asset.width * .55, height: asset.height * .55 }}>
    {/* Keep the original SVG as an image: interpolating its data URL into a
        quoted CSS mask breaks when the SVG itself contains quotes. */}
    <img src={asset.url} alt="" draggable={false} style={{ width: asset.width, height: asset.height,
      transform: `translate(-50%, -50%) rotate(${asset.rotation ?? 0}deg) scale(${asset.scale * .55})` }} />
  </span>;
  return <span aria-hidden="true" className={`symbol symbol-${name}`} style={{ "--symbol": `url("super-chat://app/symbol/${name}")` } as CSSProperties} />;
}

export function CodeBlockGlyph({ name }: { name: "react" | "code" | "copy" | "check" }) {
  return <svg aria-hidden="true" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round">
    {name === "react" ? <>
      <circle cx="12" cy="12" r="1.7" fill="currentColor" stroke="none" />
      <ellipse cx="12" cy="12" rx="10" ry="3.8" />
      <ellipse cx="12" cy="12" rx="10" ry="3.8" transform="rotate(60 12 12)" />
      <ellipse cx="12" cy="12" rx="10" ry="3.8" transform="rotate(120 12 12)" />
    </> : name === "copy" ? <>
      <rect x="8" y="8" width="13" height="13" rx="2" />
      <path d="M16 8V5a2 2 0 0 0-2-2H5a2 2 0 0 0-2 2v9a2 2 0 0 0 2 2h3" />
    </> : name === "check" ? <path d="m5 12 4 4L19 6" />
      : <><path d="m8 8-4 4 4 4m8-8 4 4-4 4m-3-12-2 16" /></>}
  </svg>;
}

export function CopyFeedbackIcon({ copied, variant }: { copied: boolean; variant: "message" | "code" }) {
  return <AnimatePresence mode="popLayout" initial={false}>
    <motion.span key={copied ? "check" : "copy"} aria-hidden="true" data-copy-feedback={copied ? "check" : "copy"}
      className={`copy-feedback ${variant}`}
      initial={{ opacity: 0, scale: .25, filter: "blur(4px)" }}
      animate={{ opacity: 1, scale: 1, filter: "blur(0px)" }}
      exit={{ opacity: 0, scale: .25, filter: "blur(4px)" }}
      transition={{ type: "spring", duration: .3, bounce: 0 }}>
      {variant === "code" ? <CodeBlockGlyph name={copied ? "check" : "copy"} /> : <Icon name={copied ? "check" : "copy"} />}
    </motion.span>
  </AnimatePresence>;
}

// InvisibleDetailsSpinner from emdash-loader-animation's animated-button page.
const spinnerPaths = [
  "M8 1.3335V3.3335",
  "M12.715 3.28369L11.3008 4.6979",
  "M14.6699 7.99707H12.6699",
  "M12.7194 12.7121L11.3052 11.2979",
  "M8 12.667V14.667",
  "M4.70083 11.2979L3.28662 12.7121",
  "M3.33643 7.99707H1.33643",
  "M4.70572 4.6979L3.2915 3.28369",
] as const;

export function Spinner({ small = false }: { small?: boolean }) {
  return <svg className={`spinner ${small ? "mini" : ""}`} aria-label="Loading" role="status"
    fill="none" width={small ? 11 : 17} height={small ? 11 : 17} viewBox="0 0 16 16">
    {spinnerPaths.map((path, index) => <path key={path} d={path} stroke="currentColor" strokeLinecap="round" strokeWidth="1.5"
      style={{ animationDelay: `${((index - spinnerPaths.length) / spinnerPaths.length) * .7}s` }} />)}
  </svg>;
}
