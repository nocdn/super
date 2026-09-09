import { createRoot } from "react-dom/client";
import { App } from "./App";
import { prewarmMarkdown } from "./Markdown";

createRoot(document.getElementById("root")!).render(<App />);
prewarmMarkdown();
