import * as Collapsible from "@radix-ui/react-collapsible";
import { memo, type ComponentProps, type ReactNode } from "react";

// Adapted from Vercel AI Elements' Chain of Thought component. Quick Chat keeps
// its native activity model, icons and timing while using the same composition.
export const ChainOfThought = memo(function ChainOfThought({
  open,
  onOpenChange,
  className = "",
  children,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  className?: string;
  children: ReactNode;
}) {
  return <Collapsible.Root open={open} onOpenChange={onOpenChange}>
    <div className={`chain-of-thought ${className}`}>{children}</div>
  </Collapsible.Root>;
});

export const ChainOfThoughtHeader = memo(function ChainOfThoughtHeader({ className = "", ...props }:
  ComponentProps<typeof Collapsible.Trigger>) {
  return <Collapsible.Trigger className={`activity-header ${className}`} {...props} />;
});

export const ChainOfThoughtContent = memo(function ChainOfThoughtContent({ className = "", children, ...props }:
  ComponentProps<typeof Collapsible.Content>) {
  return <Collapsible.Content className={`activity-content ${className}`} {...props}>
    <div className="activity-content-inner">{children}</div>
  </Collapsible.Content>;
});

export const ChainOfThoughtStep = memo(function ChainOfThoughtStep({
  icon,
  label,
  status,
  connected,
  children,
}: {
  icon: ReactNode;
  label: ReactNode;
  status: "active" | "complete" | "pending" | "failed";
  connected: boolean;
  children?: ReactNode;
}) {
  return <div className={`activity-step status-${status} ${connected ? "connected" : ""}`}>
    <div className="activity-step-icon">{icon}</div>
    <div className="activity-details">
      <div className="activity-title">{label}</div>
      {children}
    </div>
  </div>;
});
