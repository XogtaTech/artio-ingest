import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import App from "./App";
import "./styles/tokens.css";
// After tokens.css: every value in it is a var() pointing back, so the order
// is what makes the indirection resolve.
import "./styles/shadcn.css";
import "./styles/app.css";
import "./styles/snook.css";
import "./styles/motion.css";
import "./styles/workspace.css";

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <App />
  </StrictMode>,
);
