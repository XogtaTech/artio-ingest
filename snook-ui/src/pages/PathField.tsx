import { useState } from "react";
import { api } from "./../api";
import { FilePicker } from "./FilePicker";

/** A path you can type or choose.
 *
 * Every path in this tool started as a text box, which asks somebody to
 * remember a filesystem path exactly — and a path typed from memory is how a
 * pipeline comes to name a file that is not there, with the mistake surfacing
 * on the first run rather than while it is being written.
 *
 * Typing stays. Somebody pasting a path from a ticket should not have to
 * navigate to it, and the chooser cannot reach a server or a hidden directory.
 * So both, with the same field holding the answer either way.
 */
export function PathField({
  label,
  value,
  placeholder,
  kind = "file",
  prompt,
  onChange,
}: {
  label: string;
  value: string | null | undefined;
  placeholder?: string;
  kind?: "file" | "folder";
  prompt?: string;
  onChange: (path: string | null) => void;
}) {
  const [choosing, setChoosing] = useState(false);
  const [note, setNote] = useState<string | null>(null);
  // Only when the system chooser genuinely is not available — never
  // while one is merely open.
  const [fallback, setFallback] = useState(false);

  async function choose() {
    setNote(null);
    setChoosing(true);
    try {
      const { ticket } = await api.startChoose(kind, prompt);
      // Poll rather than wait: the dialog waits for a person, and a request
      // that waits with it is abandoned by the browser first.
      for (;;) {
        await new Promise((r) => setTimeout(r, 400));
        const res = await api.chooseResult(ticket);
        if (res.status === "pending") continue;
        if (res.status === "done" && res.path) onChange(res.path);
        if (res.status === "unavailable") setFallback(true);
        return;
      }
    } catch {
      setFallback(true);
    } finally {
      setChoosing(false);
    }
  }

  return (
    <label>
      {label}
      <div className="path-field">
        <input
          placeholder={placeholder}
          value={value ?? ""}
          onChange={(e) => onChange(e.target.value || null)}
        />
        <button
          type="button"
          className="secondary-button"
          onClick={choose}
          disabled={choosing}
        >
          {choosing ? "Choosing…" : "Browse…"}
        </button>
      </div>
      {note && <small>{note}</small>}
      {fallback && (
        <>
          <small>No system chooser here — browse below, or type the path.</small>
          <FilePicker
            busy={false}
            onPick={(path) => { onChange(path); setFallback(false); }}
            {...(kind === "folder"
              ? { onPickDir: (path: string) => { onChange(path); setFallback(false); } }
              : {})}
          />
        </>
      )}
    </label>
  );
}
