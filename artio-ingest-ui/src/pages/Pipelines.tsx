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
  loading,
  loadError,
  current,
  onOpen,
  onDelete,
  onImported,
  onRefresh,
  onNew,
  fallback,
  onFallbackShown,
}: {
  drafts: Draft[];
  loading: boolean;
  loadError: string | null;
  current: string;
  onOpen: (d: Draft) => void;
  onDelete: (name: string) => void;
  onImported: (d: Draft, notes: string[]) => void;
  onRefresh: () => void;
  onNew: () => void;
  fallback: boolean;
  onFallbackShown: () => void;
}) {
  const [found, setFound] = useState<DiscoveredContract[]>([]);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [notes, setNotes] = useState<string[]>([]);
  const [browsing, setBrowsing] = useState(false);
  // One filter box above two tables matched in both and refreshed neither
  // in particular. Each list owns the controls that act on it.
  const [draftFilter, setDraftFilter] = useState("");
  const [foundFilter, setFoundFilter] = useState("");
  const [rescanning, setRescanning] = useState(false);
  const [scanned, setScanned] = useState(false);
  const [scanError, setScanError] = useState(false);

  // The scan walks the disk, and leaving the page while it is walking used to
  // reject into setError — an error raised about a page you are no longer on.
  // It is abandoned on the way out instead, and an abandoned scan is not a
  // failure to report.
  useEffect(() => {
    const stop = new AbortController();
    rescan(stop.signal);
    return () => stop.abort();
  }, []);

  // The topbar's chooser found no desktop to open a window on, so the in-app
  // browser is what is left.
  useEffect(() => {
    if (fallback) { setBrowsing(true); onFallbackShown(); }
  }, [fallback]);

  async function rescan(signal?: AbortSignal) {
    setRescanning(true);
    setScanError(false);
    try {
      setFound(await api.discoverContracts(signal));
      setScanned(true);
    } catch (e) {
      if ((e as Error)?.name !== "AbortError") {
        setScanError(true);
        setError(e instanceof Error ? e.message : String(e));
      }
    } finally {
      if (!signal?.aborted) setRescanning(false);
    }
  }

  // A real installation has hundreds of these — one run of the scale matrix
  // left 241 drafts and 399 files on disk, which renders as a table nine
  // screens tall with no way to find anything in it. Matching on the fields
  // someone actually remembers: what it was called, where it came from, where
  // it lands.
  const matches = (needle: string) =>
    (...parts: (string | null | undefined)[]) =>
      !needle || parts.some((x) => (x ?? "").toLowerCase().includes(needle));

  const draftNeedle = draftFilter.trim().toLowerCase();
  const foundNeedle = foundFilter.trim().toLowerCase();
  const matchDraft = matches(draftNeedle);
  const matchFound = matches(foundNeedle);

  const when = (t?: string | null) => (t ? new Date(t).getTime() || 0 : 0);
  const allDrafts = drafts
    .filter((d) => matchDraft(d.name, d.connection, d.dest_table, d.flow))
    .sort((a, b) => when(b.updated_at) - when(a.updated_at));
  const allFound = found.filter((f) =>
    matchFound(f.name, f.source_kind, f.table, f.flow, f.path));

  // Measured on this machine: 270 drafts and 399 contracts rendered 669 rows,
  // 951 buttons and a page 42 screens tall. Nobody scrolls that. Ten at a
  // time, and the ten you get first are the ten you touched last — the one
  // you want is nearly always the one you were just working on.
  const draftPage = usePaging(allDrafts.length, draftNeedle);
  const foundPage = usePaging(allFound.length, foundNeedle);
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
          <p>Your contract workspace. Pick up a draft or explore the files already on disk.</p>
        </div>
      </div>

      <section className="workspace-summary" aria-label="Pipeline summary">
        <div><span className="eyebrow">Saved drafts</span><strong>{loading ? "…" : loadError ? "—" : drafts.length}</strong>
          <small>{loadError ? "List unavailable" : "Authoring progress on disk"}</small></div>
        <div><span className="eyebrow">Contract files</span><strong>{scanError ? "—" : rescanning || !scanned ? "…" : found.length}</strong>
          <small>{scanError ? "Scan unavailable" : "Discovered in configured locations"}</small></div>
        <div><span className="eyebrow">With a target</span><strong>{loading ? "…" : loadError ? "—" : drafts.filter((d) => d.dest_table?.trim()).length}</strong>
          <small>Drafts naming a destination table</small></div>
        <div className="summary-context"><span className="eyebrow">Author, review, return</span>
          <p>Sources, classification and contracts are independent pages. Work in the order your data needs.</p>
          <small>Configuration counts, not run health or validation.</small></div>
      </section>

      {browsing && (
        <div className="panel">
          <header>
            <div>
              <span className="eyebrow">Open existing</span>
              <h3>Browse for a contract</h3>
              <p>
                No system chooser here — the authoring API is not running on
                this machine, so browse from the list below.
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

      <div className="panel" aria-busy={loading}>
        <header>
          <div>
            <span className="eyebrow">Drafts</span>
            <h3>
              {loading ? "Loading drafts…" : loadError ? "Drafts unavailable" : draftNeedle
                ? `${allDrafts.length} of ${drafts.length}`
                : `${drafts.length} saved`}
            </h3>
          </div>
          <div className="inline-actions">
            <input
              className="text"
              style={{ minWidth: 220 }}
              aria-label="Filter drafts"
              placeholder="Filter drafts…"
              value={draftFilter}
              onChange={(e) => setDraftFilter(e.target.value)}
            />
            <button className="secondary-button" onClick={onRefresh}>
              Refresh
            </button>
          </div>
        </header>
        {loadError ? (
          <div className="empty"><h3>Drafts couldn’t be loaded</h3><p role="alert">{loadError}</p><small>Use Refresh to retry. This does not mean your drafts are gone.</small></div>
        ) : loading && !drafts.length ? (
          <div className="empty" role="status"><p>Loading saved drafts…</p></div>
        ) : drafts.length === 0 ? (
          <div className="empty">
            <span aria-hidden="true">⎘</span>
            <h3>A clear starting point for your next pipeline</h3>
            <p>No saved drafts yet. Start with a source, or open a contract you already have.</p>
            <button className="primary-button" onClick={onNew}>Create your first pipeline</button>
            <small>Save progress as you go. Publishing is always a separate action.</small>
          </div>
        ) : allDrafts.length === 0 ? (
          <div className="empty">
            <span>⌕</span><p>Nothing matches “{draftFilter}”.</p>
            <button className="secondary-button" onClick={() => setDraftFilter("")}>Clear draft filter</button>
          </div>
        ) : (
          <div className="table-scroll pipeline-table" tabIndex={0} role="region" aria-label="Saved drafts table">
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
                    <td className="mono">{d.connection || d.source_format || "—"}</td>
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
              {rescanning ? "Scanning contract files…" : scanError ? "Scan unavailable" : foundNeedle
                ? `${allFound.length} of ${found.length} contract files`
                : `${found.length} contract file${found.length === 1 ? "" : "s"}`}
            </h3>
            <p>
              Found in the places this platform writes them. Anything elsewhere
              can be browsed to.
            </p>
          </div>
          <div className="inline-actions">
            <input
              className="text"
              style={{ minWidth: 220 }}
              aria-label="Filter contract files"
              placeholder="Filter files…"
              value={foundFilter}
              onChange={(e) => setFoundFilter(e.target.value)}
            />
            {/* This one walks the disk again rather than re-reading drafts. */}
            <button className="secondary-button" onClick={() => rescan()}
                    disabled={rescanning}>
              {rescanning ? "Scanning…" : "Rescan"}
            </button>
          </div>
        </header>
        {/* Only when there is something to say. With the path box gone this
            was an empty band of padding between the header and the table. */}
        {found.length === 0 && (
          <div className="panel-body">
            <p className="empty-inline" style={{ margin: 0 }}>
              {rescanning ? "Scanning configured locations…" : scanError
                ? "Contract discovery is unavailable. Use Rescan to retry."
                : "Nothing found in the places this platform writes. A contract kept anywhere else opens through Open existing above."}
            </p>
          </div>
        )}
        {found.length > 0 && allFound.length === 0 && <div className="empty">
          <span aria-hidden="true">⌕</span><p>No contract files match “{foundFilter}”.</p>
          <button className="secondary-button" onClick={() => setFoundFilter("")}>Clear file filter</button>
        </div>}
        {allFound.length > 0 && (
          <div className="table-scroll pipeline-table" tabIndex={0} role="region" aria-label="Discovered contract files table">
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
