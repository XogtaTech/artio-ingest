import { useEffect, useState } from "react";
import { api, type Draft, type DiscoveredContract } from "./../api";
import { FilePicker } from "./FilePicker";
import { Pager, usePaging } from "./Pager";

/** Existing pipelines: saved drafts, and contracts found on disk.
 *
 * Without this the tool could only author. A contract outlives the session that
 * wrote it — committed to git, hand-edited, produced by an older version — and a
 * generator you cannot read back into is used once and then abandoned for a text
 * editor. */
export function PipelinesPage({
  drafts,
  current,
  onOpen,
  onDelete,
  onImported,
  onRefresh,
  onNew,
}: {
  drafts: Draft[];
  current: string;
  onOpen: (d: Draft) => void;
  onDelete: (name: string) => void;
  onImported: (d: Draft, notes: string[]) => void;
  onRefresh: () => void;
  onNew: () => void;
}) {
  const [found, setFound] = useState<DiscoveredContract[]>([]);
  const [path, setPath] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [notes, setNotes] = useState<string[]>([]);
  const [browsing, setBrowsing] = useState(false);
  const [filter, setFilter] = useState("");

  useEffect(() => {
    api.discoverContracts().then(setFound).catch((e) =>
      setError(e instanceof Error ? e.message : String(e)));
  }, []);

  // A real installation has hundreds of these — one run of the scale matrix
  // left 241 drafts and 399 files on disk, which renders as a table nine
  // screens tall with no way to find anything in it. Matching on the fields
  // someone actually remembers: what it was called, where it came from, where
  // it lands.
  const needle = filter.trim().toLowerCase();
  const match = (...parts: (string | null | undefined)[]) =>
    !needle || parts.some((p) => (p ?? "").toLowerCase().includes(needle));

  const when = (t?: string | null) => (t ? new Date(t).getTime() || 0 : 0);
  const allDrafts = drafts
    .filter((d) => match(d.name, d.connection, d.dest_table, d.flow))
    .sort((a, b) => when(b.updated_at) - when(a.updated_at));
  const allFound = found.filter((f) =>
    match(f.name, f.source_kind, f.table, f.flow, f.path));

  // Measured on this machine: 270 drafts and 399 contracts rendered 669 rows,
  // 951 buttons and a page 42 screens tall. Nobody scrolls that. Ten at a
  // time, and the ten you get first are the ten you touched last — the one
  // you want is nearly always the one you were just working on.
  const draftPage = usePaging(allDrafts.length, needle);
  const foundPage = usePaging(allFound.length, needle);
  const shownDrafts = allDrafts.slice(draftPage.from, draftPage.to);
  const shownFound = allFound.slice(foundPage.from, foundPage.to);

  async function load(p: string) {
    setBusy(true);
    setError(null);
    setNotes([]);
    try {
      const r = await api.importContract(p);
      setNotes(r.notes);
      setBrowsing(false);
      onRefresh();
      onImported(r.draft, r.notes);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="page-stack">
      <div className="intro-row">
        <div>
          <h2>Pipelines</h2>
          <p>Saved drafts, and contract files found on disk.</p>
        </div>
        <div className="inline-actions">
          <input
            className="text"
            style={{ minWidth: 260 }}
            aria-label="Filter pipelines by name, source or target"
            placeholder="Filter by name, source, target…"
            value={filter}
            onChange={(e) => setFilter(e.target.value)}
          />
          <button
            className="secondary-button"
            onClick={() => setBrowsing((b) => !b)}
          >
            {browsing ? "Close browser" : "Open existing…"}
          </button>
          <button className="secondary-button" onClick={onRefresh}>Refresh</button>
        </div>
      </div>

      {browsing && (
        <div className="panel">
          <header>
            <div>
              <span className="eyebrow">Open existing</span>
              <h3>Browse for a contract</h3>
              <p>
                Anywhere on disk, whether or not it was found below. Discovery
                only looks where this platform writes.
              </p>
            </div>
            <button className="secondary-button" onClick={() => setBrowsing(false)}>
              Close
            </button>
          </header>
          <div className="panel-body">
            <FilePicker onPick={load} busy={busy} />
          </div>
        </div>
      )}

      {error && <p className="form-error" style={{ marginTop: 0 }}>{error}</p>}
      {notes.map((n) => <p className="inline-notice" style={{ margin: 0 }} key={n}>{n}</p>)}

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">Drafts</span>
            <h3>
              {needle ? `${allDrafts.length} of ${drafts.length}` : `${drafts.length} saved`}
            </h3>
          </div>
        </header>
        {drafts.length === 0 ? (
          <div className="empty">
            <span>⎘</span>
            <p>No drafts yet.</p>
            <button className="primary-button" onClick={onNew}>New pipeline</button>
          </div>
        ) : allDrafts.length === 0 ? (
          <div className="empty"><span>⌕</span><p>Nothing matches “{filter}”.</p></div>
        ) : (
          <div className="table-scroll">
            <table>
              <thead>
                <tr>
                  <th>Name</th><th>Source</th><th>Flow</th><th>Target</th>
                  <th>Tokenized</th><th>Updated</th><th />
                </tr>
              </thead>
              <tbody>
                {shownDrafts.map((d) => (
                  <tr key={d.name}>
                    <td>
                      <strong>{d.name}</strong>
                      {d.name === current && <small>open</small>}
                    </td>
                    <td className="mono">{d.connection ?? "—"}</td>
                    <td className="mono">{d.flow}</td>
                    <td className="mono">{d.dest_table ?? "—"}</td>
                    <td>
                      {d.tokenization_columns.length}
                      {d.tokenization_columns.length > 0 && !d.accepted_by && (
                        <small className="status-text warning">unaccepted</small>
                      )}
                    </td>
                    <td><small>{d.updated_at ?? "—"}</small></td>
                    <td>
                      <div className="table-actions">
                        <button className="link-button" onClick={() => onOpen(d)}
                                disabled={d.name === current}>
                          Open
                        </button>
                        <button
                          className="link-button link-danger"
                          // A draft is somebody's accepted classification —
                          // which columns are personal data and what is done
                          // about them. It sat one unguarded click away from
                          // gone, in a table where the row above it is Open.
                          onClick={() => {
                            if (confirm(
                              `Delete the draft “${d.name}”?\n\n` +
                              `${d.tokenization_columns.length} classified ` +
                              `column(s) go with it. This cannot be undone.`))
                              onDelete(d.name);
                          }}
                        >
                          Delete
                        </button>
                      </div>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
            <Pager {...draftPage} total={allDrafts.length} unit="drafts" />
          </div>
        )}
      </div>

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">On disk</span>
            <h3>
              {needle
                ? `${allFound.length} of ${found.length} contract files`
                : `${found.length} contract file${found.length === 1 ? "" : "s"}`}
            </h3>
            <p>
              Found in the places this platform writes them. Anything elsewhere
              can be browsed to.
            </p>
          </div>
          <button className="secondary-button" onClick={() => setBrowsing((b) => !b)}>
            {browsing ? "Close browser" : "Browse…"}
          </button>
        </header>
        <div className="panel-body">
          {found.length === 0 && (
            <p className="empty-inline" style={{ marginBottom: 10 }}>
              Nothing found in the places this platform writes. A contract kept
              anywhere else opens through Open existing above.
            </p>
          )}
          <details className="disclosure">
            <summary>Load by path</summary>
            <div className="inline-actions" style={{ marginTop: 10 }}>
              <input
                className="text"
                style={{ minWidth: 420 }}
                aria-label="Path to a contract file to load"
                placeholder="/path/to/contract.yaml"
                value={path}
                onChange={(e) => setPath(e.target.value)}
              />
              <button className="secondary-button" onClick={() => load(path)}
                      disabled={!path.trim() || busy}>
                {busy ? "Loading…" : "Load"}
              </button>
            </div>
          </details>
        </div>
        {allFound.length > 0 && (
          <div className="table-scroll">
            <table>
              <thead>
                <tr><th>Name</th><th>Source</th><th>Flow</th><th>Target</th><th>Tokenized</th><th>Path</th><th /></tr>
              </thead>
              <tbody>
                {shownFound.map((f) => (
                  <tr key={f.path}>
                    <td><strong>{f.name}</strong></td>
                    <td className="mono">{f.source_kind ?? "—"}</td>
                    <td className="mono">{f.flow ?? "—"}</td>
                    <td className="mono">{f.table ?? "—"}</td>
                    <td>{f.tokenized_columns}</td>
                    <td><small className="mono">{f.path}</small></td>
                    <td>
                      <button className="link-button" onClick={() => load(f.path)} disabled={busy}>
                        Load
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
            <Pager {...foundPage} total={allFound.length} unit="files" />
          </div>
        )}
      </div>
    </div>
  );
}
