import { useEffect, useState } from "react";
import { api, type CatalogRef, type Draft } from "./../api";

/** Where the pipeline lands.
 *
 * The same split as the source side. A catalog is an endpoint plus the
 * credentials to reach it, shared by everything that writes through it; the
 * table is the job's own choice. Holding the address on every job meant 244
 * copies of one catalog — and they drifted, four of them spelling it
 * `/catalog` while the rest did not.
 *
 * The table is picked from what is actually in the catalog, and its columns are
 * shown, so a mismatch against the source schema is visible here rather than
 * after a run has read the whole source and tried to commit. A table that is not
 * there yet is a normal state and says so.
 */
export function DestinationPanel({
  draft, onChange, sourceColumns,
}: {
  draft: Draft;
  onChange: (patch: Partial<Draft>) => void;
  /** Destination names the pipeline will write, for comparing against a table
   *  that already exists. */
  sourceColumns: string[];
}) {
  const [catalogs, setCatalogs] = useState<CatalogRef[]>([]);
  const [namespaces, setNamespaces] = useState<string[]>([]);
  const [tables, setTables] = useState<string[]>([]);
  const [columns, setColumns] = useState<{ name: string; type: string }[]>([]);
  const [exists, setExists] = useState<boolean | null>(null);
  const [note, setNote] = useState<string | null>(null);
  const [namespace, setNamespace] = useState("");

  const chosen = draft.catalog ?? "";
  const mirrors = draft.mirrors ?? [];
  const also = draft.catalogs_also ?? [];
  const writtenMirrors = mirrors.map((m) => m.trim().replace(/\/$/, "")).filter(Boolean);
  // A catalog can only be told about files that were written: the mirror
  // an entry reads has to be one of the locations above, and a catalog is
  // told once.
  const alsoProblem =
    also.some((a) => a.catalog && a.catalog === chosen)
      ? "That is the catalog this pipeline already commits to."
      : also.some((a, i) => a.catalog && also.findIndex((b) => b.catalog === a.catalog) !== i)
        ? "A catalog is named twice; it would be told about the same files twice."
        : also.some((a) => a.mirror && !writtenMirrors.includes(a.mirror.trim().replace(/\/$/, "")))
          ? "An entry reads a location that is not one of the mirrors above."
          : null;

  // The same two clashes the contract refuses at load. Said here instead, while
  // the person who typed it is still looking at it.
  const landed = catalogs.find((c) => c.name === chosen)?.landed_prefix ?? "";
  const trimmed = mirrors.map((m) => m.trim().replace(/\/$/, ""));
  const mirrorProblem =
    trimmed.some((m, i) => m && trimmed.indexOf(m) !== i)
      ? "A location is named twice. Two writers would race for one object."
      : landed && trimmed.includes(landed.trim().replace(/\/$/, ""))
        ? `That is where this pipeline already lands (${landed}).`
        : null;

  // An empty dropdown and an unreachable API look identical on screen, so
  // every one of these says which it was.
  useEffect(() => {
    api.catalogs().then(setCatalogs)
      .catch((e) => setNote(`could not list catalogs: ${e instanceof Error ? e.message : String(e)}`));
  }, []);

  useEffect(() => {
    if (!chosen) { setNamespaces([]); setNote(null); return; }
    api.browseCatalog(chosen)
      .then((r) => {
        setNamespaces(r.namespaces);
        // A catalog that cannot be enumerated is still usable — the name can be
        // typed. Saying why beats an empty dropdown with no explanation.
        setNote(r.ok ? null : r.detail);
      })
      .catch((e) => setNote(e instanceof Error ? e.message : String(e)));
  }, [chosen]);

  useEffect(() => {
    if (!chosen || !namespace) { setTables([]); return; }
    api.browseCatalog(chosen, { namespace })
      // A namespace that is not in the catalog yet lists no tables, and the
      // API says so with null rather than an empty list; the panel must not
      // fall over on the one answer that leads to "create it on the first run".
      .then((r) => { setTables(r.tables ?? []); })
      .catch((e) => {
        setTables([]);
        setNote(`could not list tables: ${e instanceof Error ? e.message : String(e)}`);
      });
  }, [chosen, namespace]);

  // What the chosen table actually holds, if it holds anything yet.
  useEffect(() => {
    const t = draft.dest_table;
    if (!chosen || !t || !t.includes(".")) { setColumns([]); setExists(null); return; }
    let live = true;
    api.browseCatalog(chosen, { table: t })
      .then((r) => {
        if (!live) return;
        setColumns(r.columns);
        // A namespace the catalog does not hold yet answers with no verdict
        // and a reason; the table is then certainly not there, and the
        // "create it on the first run" decision has to be offered.
        setExists(r.exists ?? (r.detail ? false : null));
      })
      .catch((e) => {
        if (!live) return;
        setColumns([]);
        setExists(null);
        setNote(`could not read ${t}: ${e instanceof Error ? e.message : String(e)}`);
      });
    return () => { live = false; };
  }, [chosen, draft.dest_table]);

  const have = new Set(columns.map((c) => c.name.toUpperCase()));
  const missing = exists
    ? sourceColumns.filter((c) => !have.has(c.toUpperCase()))
    : [];

  return (
    <div className="authoring-panel">
      <header>
        <div>
          <span className="eyebrow">Destination</span>
          <h3>Where it lands</h3>
        </div>
      </header>

      <div className="form-grid">
        <label>
          Catalog
          <select
            value={chosen}
            onChange={(e) => onChange({ catalog: e.target.value || null })}
          >
            <option value="">— choose —</option>
            {catalogs.map((c) => (
              <option key={c.name} value={c.name}>
                {c.name} · {c.uri}
              </option>
            ))}
          </select>
        </label>

        <label>
          Namespace
          {namespaces.length > 0 ? (
            <select value={namespace} onChange={(e) => setNamespace(e.target.value)}>
              <option value="">— choose —</option>
              {namespaces.map((n) => <option key={n} value={n}>{n}</option>)}
            </select>
          ) : (
            <input
              placeholder="raw"
              value={namespace}
              onChange={(e) => setNamespace(e.target.value)}
            />
          )}
        </label>

        <label>
          Table
          {tables.length > 0 ? (
            <select
              value={draft.dest_table ?? ""}
              onChange={(e) => onChange({ dest_table: e.target.value || null })}
            >
              <option value="">— choose, or name a new one below —</option>
              {tables.map((t) => <option key={t} value={t}>{t}</option>)}
            </select>
          ) : (
            <input
              placeholder="raw.customers"
              value={draft.dest_table ?? ""}
              onChange={(e) => onChange({ dest_table: e.target.value || null })}
            />
          )}
        </label>

        {tables.length > 0 && (
          <label>
            {/* Distinct from the picker above on purpose: two controls both
                called "table" read as a choice between two lists rather than
                as "pick one that exists, or name one that does not". */}
            New table name
            <input
              placeholder={namespace ? `${namespace}.new_table` : "raw.new_table"}
              value={draft.dest_table ?? ""}
              onChange={(e) => onChange({ dest_table: e.target.value || null })}
            />
          </label>
        )}
      </div>

      <div className="repeat-list">
        <header>
          <div>
            <span className="eyebrow">Also write to</span>
            <h3>
              {mirrors.length === 0
                ? "One destination"
                : `${mirrors.length} more location${mirrors.length === 1 ? "" : "s"}`}
            </h3>
            <p>
              Every shard goes to these at the same time as the primary, from one
              read of the source — not a second run, which would read twice and
              could disagree if the source moved. Any location failing fails the
              run: a copy believed to exist and absent is worse than not having
              asked for one.
            </p>
          </div>
          <button
            className="secondary-button"
            onClick={() => onChange({ mirrors: [...mirrors, ""] })}
          >
            Add location
          </button>
        </header>

        {mirrors.length === 0 ? (
          <p className="empty-inline">
            Add a location to keep a second copy written in the same pass.
          </p>
        ) : (
          mirrors.map((m, i) => (
            <div
              className="repeat-row"
              key={i}
              style={{ gridTemplateColumns: "minmax(0, 1fr) auto" }}
            >
              <label>
                Location
                <input
                  value={m}
                  placeholder="gs://dr/customer"
                  onChange={(e) =>
                    onChange({
                      mirrors: mirrors.map((x, j) => (j === i ? e.target.value : x)),
                    })}
                />
              </label>
              <button
                className="danger-button"
                onClick={() =>
                  onChange({ mirrors: mirrors.filter((_, j) => j !== i) })}
              >
                Remove
              </button>
            </div>
          ))
        )}

        <header className="section-header" style={{ marginTop: 18 }}>
          <div>
            <p className="eyebrow">Also commit into</p>
            <p className="status-text" style={{ margin: 0, fontWeight: 400 }}>
              A mirror is a copy. Naming a catalog here makes that copy a table
              there too: the same load, the same partition replaced, the same
              schema evolution, committed into each catalog over the mirror it
              reads. Any catalog not told fails the run, and is named.
            </p>
          </div>
          <button
            className="secondary-button"
            disabled={writtenMirrors.length === 0}
            title={writtenMirrors.length === 0 ? "Add a mirror location first" : ""}
            onClick={() => onChange({ catalogs_also: [...also, { catalog: "", mirror: writtenMirrors[0] ?? "" }] })}
          >
            Add catalog
          </button>
        </header>
        {alsoProblem && <p className="status-text" style={{ color: "var(--danger, #a8402f)" }}>{alsoProblem}</p>}
        {also.length === 0 ? (
          <p className="empty-inline">
            No further catalog. The mirrors above are copies and nothing more.
          </p>
        ) : (
          also.map((a, i) => (
            <div
              className="repeat-row"
              key={i}
              style={{ gridTemplateColumns: "minmax(0, 1fr) minmax(0, 1fr) auto" }}
            >
              <label>
                Catalog
                <select
                  value={a.catalog}
                  onChange={(e) =>
                    onChange({
                      catalogs_also: also.map((x, j) => (j === i ? { ...x, catalog: e.target.value } : x)),
                    })}
                >
                  <option value="">choose a catalog</option>
                  {catalogs.filter((c) => c.name !== chosen).map((c) => (
                    <option key={c.name} value={c.name}>{c.name} · {c.provider}</option>
                  ))}
                </select>
              </label>
              <label>
                Over the mirror
                <select
                  value={a.mirror}
                  onChange={(e) =>
                    onChange({
                      catalogs_also: also.map((x, j) => (j === i ? { ...x, mirror: e.target.value } : x)),
                    })}
                >
                  {writtenMirrors.map((m) => (
                    <option key={m} value={m}>{m}</option>
                  ))}
                </select>
              </label>
              <button
                className="danger-button"
                onClick={() => onChange({ catalogs_also: also.filter((_, j) => j !== i) })}
              >
                Remove
              </button>
            </div>
          ))
        )}

        {mirrorProblem && (
          <p className="form-error" style={{ margin: 0 }}>{mirrorProblem}</p>
        )}
      </div>

      {note && (
        <p className="inline-notice" style={{ margin: "14px 0 0" }}>
          {note} — type the namespace and table instead. Listing a catalog is a
          separate permission from writing to it.
        </p>
      )}

      {exists === false && draft.dest_table && (
        <div className="inline-notice" style={{ margin: "14px 0 0" }}>
          <p style={{ margin: 0 }}>
            <code>{draft.dest_table}</code> is not in this catalog yet.
          </p>
          <label style={{ display: "block", marginTop: 10 }}>
            <input
              type="checkbox"
              checked={!!draft.create_if_absent}
              onChange={(e) => onChange({ create_if_absent: e.target.checked })}
            />{" "}
            Create it on the first run, from the schema this pipeline writes.
          </label>
          <small className="status-text">
            Recorded in the contract, so the decision is reviewable in git rather
            than being a property of how a run happens to behave. Left off, a run
            against a missing table stops instead.
          </small>
        </div>
      )}

      {exists && (
        <div style={{ marginTop: 14 }}>
          <p className="status-text muted" style={{ margin: "0 0 8px" }}>
            {draft.dest_table} exists · {columns.length} column
            {columns.length === 1 ? "" : "s"}
          </p>
          {missing.length > 0 && (
            <p className="form-error" style={{ margin: "0 0 8px" }}>
              {missing.length} column{missing.length === 1 ? "" : "s"} this
              pipeline writes {missing.length === 1 ? "is" : "are"} not on the
              table: <code>{missing.slice(0, 6).join(", ")}</code>
              {missing.length > 6 ? " …" : ""}. The run would be refused.
            </p>
          )}
          <div className="table-scroll" style={{ maxHeight: 220 }}>
            <table>
              <thead><tr><th>Column</th><th>Type</th></tr></thead>
              <tbody>
                {columns.map((c) => (
                  <tr key={c.name}>
                    <td className="mono">{c.name}</td>
                    <td className="mono"><small>{c.type}</small></td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      )}

      <details className="disclosure">
        <summary>Why the catalog is not part of the pipeline</summary>
        <div className="disclosure-body">
          <p>
            A catalog is an endpoint and the credentials to reach it — shared by
            everything that writes through it, rotated on its own schedule. Held
            on each job instead, it was copied 244 times and drifted: four
            pipelines here spelled the same address with a <code>/catalog</code>{" "}
            suffix and nothing noticed, because nothing held the spelling in one
            place.
          </p>
          <p>
            The table is the job's own choice, so it stays on the job — which is
            what lets many pipelines write into one catalog.
          </p>
        </div>
      </details>
    </div>
  );
}
