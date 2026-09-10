import { useEffect, useRef, useState } from "react";

export type NavigationCommand = { id: string; label: string; detail: string; run: () => void };

/** Navigation only. Native modal semantics provide inert background, Escape,
 * focus containment and restoration without an application-wide key trap. */
export function CommandPalette({ open, onClose, commands }: {
  open: boolean;
  onClose: () => void;
  commands: NavigationCommand[];
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const search = useRef<HTMLInputElement>(null);
  const [query, setQuery] = useState("");
  const matches = commands.filter((c) =>
    `${c.label} ${c.detail}`.toLowerCase().includes(query.trim().toLowerCase()));

  useEffect(() => {
    if (!open) return;
    const previous = document.activeElement as HTMLElement | null;
    setQuery("");
    dialog.current?.showModal();
    search.current?.focus();
    return () => {
      dialog.current?.close();
      if (previous?.isConnected) previous.focus();
    };
  }, [open]);

  function activate(command: NavigationCommand) {
    onClose();
    // Restore the dialog's trigger first, then let navigation focus the page.
    requestAnimationFrame(command.run);
  }

  return (
    <dialog ref={dialog} className="command-palette" aria-labelledby="command-title"
      aria-describedby="command-hint" onCancel={onClose}
      onClick={(e) => { if (e.target === e.currentTarget) onClose(); }}
      onKeyDown={(e) => {
        // Search inputs consume Escape to clear text in Chromium. Close on
        // keydown so one Escape always dismisses the palette, query or not.
        if (e.key === "Escape") {
          e.preventDefault(); e.stopPropagation(); onClose(); return;
        }
        if (e.key === "Tab") {
          const stops = Array.from(dialog.current?.querySelectorAll<HTMLElement>("button, input") ?? []);
          if (!stops.length) return;
          // Safari's default Tab policy skips buttons. Cycle every stop
          // explicitly, not only the boundary stops, for consistent behavior.
          e.preventDefault();
          const current = stops.indexOf(document.activeElement as HTMLElement);
          const next = e.shiftKey ? (current <= 0 ? stops.length - 1 : current - 1)
            : (current + 1) % stops.length;
          stops[next].focus();
          return;
        }
        if (e.key !== "ArrowDown" && e.key !== "ArrowUp") return;
        e.preventDefault();
        const items = Array.from(dialog.current?.querySelectorAll<HTMLButtonElement>(".command-result") ?? []);
        if (!items.length) return;
        const index = items.indexOf(document.activeElement as HTMLButtonElement);
        const next = e.key === "ArrowDown" ? (index + 1) % items.length
          : (index <= 0 ? items.length - 1 : index - 1);
        items[next].focus();
      }}>
      <div className="command-heading">
        <h2 id="command-title">Go to…</h2>
        <button className="secondary-button" onClick={onClose} aria-label="Close search">Esc</button>
      </div>
      <input ref={search} type="search" className="command-search"
        aria-label="Search pages" placeholder="Search pages, sources, review…"
        value={query} onChange={(e) => setQuery(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Enter" && matches.length) {
            e.preventDefault(); activate(matches[0]);
          }
        }} />
      <div className="command-results" aria-label="Matching pages">
        {matches.map((c) => (
          <button key={c.id} className="command-result" onClick={() => activate(c)}>
            <span><strong>{c.label}</strong><small>{c.detail}</small></span>
            <span aria-hidden="true">↵</span>
          </button>
        ))}
        {!matches.length && <p className="command-empty" role="status">No pages match “{query}”. Try “sources” or “review”.</p>}
      </div>
      <p id="command-hint">↑ ↓ to move · Enter to open · Esc to close. Navigation only; your draft stays open.</p>
    </dialog>
  );
}