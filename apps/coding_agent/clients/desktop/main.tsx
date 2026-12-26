import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import "@fontsource/hanken-grotesk/latin-400.css";
import "@fontsource/hanken-grotesk/latin-500.css";
import "@fontsource/hanken-grotesk/latin-600.css";
import "@fontsource/commit-mono/latin-400.css";
import "../../../../clients/desktop/src/styles/tokens.css";
import "../../../../clients/desktop/src/styles/app.css";
import { App } from "../../../../clients/desktop/src/App";
import { codingAgent } from "./index";

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <App products={[codingAgent]} />
  </StrictMode>,
);
