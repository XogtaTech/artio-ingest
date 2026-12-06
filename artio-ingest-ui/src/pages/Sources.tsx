import { useEffect, useMemo, useState } from "react";
import { missingForSource } from "./sourceReady";
import {
  api, type Connection, type Discovery, type Draft, type SourceKind, type TableRef,
} from "./../api";
import { PathField } from "./PathField";
import { FilePicker } from "./FilePicker";

/** What this pipeline reads.
 *
 * A connection holds what is shared and secret — a host, a credential, rotated
 * on its own schedule and kept out of the contract. Which table, or which file,
 * is the pipeline's own choice and lives on the pipeline.
 *
 * Keeping them together meant one connection per table: 127 records describing
 * 8 databases, a credential change touching eighteen of them, and no way for two
 * pipelines to read the same database. Files were worse — 75 paths, 75 unique,
 * none holding a credential, each naming a path the contract writes out inline
 * anyway. So files have no connection here at all.
 */
export function SourcesPage({
  kinds,
  kindsError,
  connections, selected, onSelect, onCreated, discovery, onDiscover, busy,
  canManage = true,
  draft, onSourceChange,
}: {
  kinds: SourceKind[];
  kindsError: string | null;
  connections: Connection[];
  selected: string;
  onSelect: (name: string) => void;
  onCreated: () => void;
  /** False when the signed-in person is not in the admin group.
   *
   * Adding and removing connections decides which databases every pipeline in
   * this installation may read, so the server restricts it. This hides the
   * controls rather than letting somebody fill in a form that is going to be
   * refused — the refusal is the same either way, but a disabled control with
   * a reason is a better answer than a failed submit. */
  canManage?: boolean;
  discovery: Discovery | null;
  onDiscover: () => void;
  busy: boolean;
  draft: Draft;
  onSourceChange: (patch: Partial<Draft>) => void;
}) {
  const [adding, setAdding] = useState(false);
  const [newConn, setNewConn] = useState<Partial<Connection>>({
    kind: "postgres", environment: "dev",
  });
  const [error, setError] = useState<string | null>(null);

  const [tables, setTables] = useState<TableRef[]>([]);
  const [tableNote, setTableNote] = useState<string | null>(null);
  const [browsing, setBrowsing] = useState(false);

  // The catalogue comes from the API. Holding a copy here is what left five
  // engines and three file formats unusable from the UI that supports them.

  const databases = kinds.filter((k) => k.category === "database");
  const files = kinds.filter((k) => k.category === "file");
  const streams = kinds.filter((k) => k.category === "stream");
  // Kafka is offered as a source and needs a connection, so a connection has to
  // be makeable for it. Listing only the database kinds meant the engine could
  // never be chosen, the brokers had nowhere to go, and the topic field — which
  // waits for a connection — never appeared. The source type was a dead end.
  const connectable = useMemo(() => [...databases, ...streams], [databases, streams]);
  const dbConnections = useMemo(
    () => connections.filter((c) => connectable.some((k) => k.kind === c.kind)),
    [connections, connectable]);
  const newConnIsStream = streams.some((k) => k.kind === newConn.kind);
  // A connector takes its own settings as options; they are written one
  // key=value per line and stored as they are (never a credential).
  const newConnKind = connectable.find((k) => k.kind === newConn.kind);
  const newConnIsConnector = !!newConnKind?.connector;
  const optionsText = Object.entries(newConn.options ?? {}).map(([k, v]) => `${k}=${v}`).join("\n");
  const setOptionsText = (text: string) => {
    const options: Record<string, string> = {};
    for (const line of text.split("\n")) {
      const i = line.indexOf("=");
      if (i > 0) options[line.slice(0, i).trim()] = line.slice(i + 1).trim();
    }
    setNewConn({ ...newConn, options });
  };

  const chosen = connections.find((c) => c.name === selected);
  const readingAFile = !!draft.source_format &&
    files.some((k) => k.kind === draft.source_format);
  // A stream is connection-shaped: the brokers are shared between pipelines and
  // the topic is per job, exactly as a DSN and a table are.
  const readingAStream = !!draft.source_format &&
    streams.some((k) => k.kind === draft.source_format);
  // A copybook describes a mainframe record, fixed or variable, in EBCDIC.
  // A positional file is the other case: ASCII, described by the column
  // positions the person holding it already has.
  const needsCopybook = draft.source_format === "copybook";
  const needsLayout = draft.source_format === "fixed";
  const layout = draft.layout ?? [];
  const encoding = draft.encoding ?? (needsLayout ? "ascii" : "ebcdic");
  // An example of the right sort of file. Every kind offered a .csv, including
  // the ones that cannot be one.
  const fileExample = ({
    csv: "/data/customers.csv",
    jsonl: "/data/customers.jsonl",
    parquet: "/data/customers.parquet",
    avro: "/data/customers.avro",
    copybook: "/data/CUSTOMER.EBCDIC",
    fixed: "/data/customers.txt",
  } as Record<string, string>)[draft.source_format ?? ""] ?? "/data/customers.dat";

  // Offer the tables the connection can actually see, so a pipeline can be
  // pointed at one without anybody knowing its name in advance.
  useEffect(() => {
    if (!selected || !chosen || !databases.some((k) => k.kind === chosen.kind)) {
      setTables([]); setTableNote(null); return;
    }
    api.connectionTables(selected)
      .then((r) => {
        setTables(r.tables);
        // Enumerating a catalog is a different grant from reading a table.
        // Plenty of production accounts have the second and not the first, so
        // this is a note beside a text box, not an error.
        setTableNote(r.listable ? null : r.detail);
      })
      .catch((e) => { setTables([]); setTableNote(e instanceof Error ? e.message : String(e)); });
  }, [selected, chosen?.kind, databases.length]);

  // Connections could be made from here and never removed, so a typo or a
  // dead host stayed in the list for good. Guarded like the draft delete: a
  // connection is shared by every pipeline that names it.
  async function removeConnection(name: string) {
    if (!confirm(
      `Delete the connection “${name}”?\n\n` +
      `Contracts already written are unaffected — they carry the DSN ` +
      `reference, not this name — so nothing running changes. Drafts here ` +
      `that name it cannot be rendered until they point somewhere else.`)) return;
    setError(null);
    try {
      await api.deleteConnection(name);
      if (selected === name) onSelect("");
      onCreated();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    }
  }

  async function saveConnection() {
    setError(null);
    try {
      await api.createConnection(newConn);
      setAdding(false);
      setNewConn({ kind: "postgres", environment: "dev" });
      onCreated();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    }
  }

  const connField = (k: keyof Connection, label: string, placeholder = "") => (
    <label>
      {label}
      <input
        placeholder={placeholder}
        value={(newConn[k] as string) ?? ""}
        onChange={(e) => setNewConn({ ...newConn, [k]: e.target.value })}
      />
    </label>
  );

  // What is still missing, rather than merely whether anything is. The button
  // was disabled with no reason given, so pressing it did nothing and said
  // nothing — a copybook on its own looks complete until you know a file is
  // wanted too.
  const missing = missingForSource(draft, selected, kinds);

  return (
    <div className="page-stack">
      <div className="intro-row">
        <div>
          <h2>Source</h2>
          <p>What this pipeline reads. Samples are decoded the way the pipeline will decode them.</p>
        </div>
      </div>

      {kindsError && (
        <p className="inline-notice error" style={{ margin: 0 }}>
          Could not load the source types: {kindsError}. The list below is empty
          because of that, not because there are none.
        </p>
      )}

      <div className="authoring-panel">
        <header>
          <div>
            <span className="eyebrow">Reads from</span>
            <h3>A file, or a table in a database</h3>
          </div>
        </header>
        <div className="form-grid">
          <label>
            Source type
            <select
              value={draft.source_format ?? ""}
              onChange={(e) => {
                const kind = e.target.value;
                const isFile = files.some((k) => k.kind === kind);
                const isStream = streams.some((k) => k.kind === kind);
                onSourceChange({
                  source_format: kind || null,
                  // Switching between a file, a database and a stream leaves
                  // the others behind, which would otherwise be rendered into
                  // the contract as a source it no longer reads. A topic is
                  // held in source_table: it is what the job reads from the
                  // endpoint, which is the same role a table plays.
                  ...(isFile
                    ? { source_table: null, source_query: null }
                    : { source_path: null, copybook: null }),
                  ...(isStream ? { source_query: null } : {}),
                });
                if (isFile) onSelect("");
              }}
            >
              <option value="">— choose —</option>
              <optgroup label="Databases">
                {databases.map((k) => <option key={k.kind} value={k.kind}>{k.kind}</option>)}
              </optgroup>
              <optgroup label="Files">
                {files.map((k) => <option key={k.kind} value={k.kind}>{k.kind}</option>)}
              </optgroup>
              {streams.length > 0 && (
                <optgroup label="Streams">
                  {streams.map((k) => <option key={k.kind} value={k.kind}>{k.kind}</option>)}
                </optgroup>
              )}
            </select>
          </label>

          {!readingAFile && draft.source_format && (
            <label>
              Connection
              <select value={selected} onChange={(e) => onSelect(e.target.value)}>
                <option value="">— choose —</option>
                {connections
                  .filter((c) => c.kind === draft.source_format)
                  .map((c) => (
                    <option key={c.name} value={c.name}>
                      {c.name} · {c.environment}
                    </option>
                  ))}
              </select>
            </label>
          )}

          {readingAStream && selected && (
            <label>
              Topic
              <input
                placeholder="claims-stream"
                value={draft.source_table ?? ""}
                onChange={(e) => onSourceChange({ source_table: e.target.value || null })}
              />
              <small>
                Read schema samples the topic from its first offsets and proposes the
                columns the messages carry; the list below is what the contract declares.
              </small>
            </label>
          )}

          {!readingAFile && !readingAStream && selected && (
            <label>
              Table
              {tables.length > 0 ? (
                <select
                  value={draft.source_table ?? ""}
                  onChange={(e) => onSourceChange({ source_table: e.target.value || null })}
                >
                  <option value="">— choose —</option>
                  {tables.map((t) => (
                    <option key={t.qualified} value={t.qualified}>
                      {t.qualified}{t.kind === "view" ? " (view)" : ""}
                    </option>
                  ))}
                </select>
              ) : (
                <input
                  placeholder="public.customers"
                  value={draft.source_table ?? ""}
                  onChange={(e) => onSourceChange({ source_table: e.target.value || null })}
                />
              )}
            </label>
          )}

          {!readingAFile && !readingAStream && selected && (
            <label className="span-two">
              Or a query
              <textarea
                rows={3}
                placeholder="select id, updated_at from public.customers where region = 'CA'"
                value={draft.source_query ?? ""}
                onChange={(e) => onSourceChange({
                  source_query: e.target.value || null,
                  // One or the other. A contract carrying both says two things
                  // about what it reads, and the engine takes the query.
                  ...(e.target.value ? { source_table: null } : {}),
                })}
              />
              <small>
                Read a query's result instead of a whole table.
              </small>
            </label>
          )}

          {readingAFile && (
            <PathField
              label="File"
              kind="file"
              prompt="Choose the file this pipeline reads"
              placeholder={fileExample}
              value={draft.source_path}
              onChange={(v) => onSourceChange({ source_path: v })}
            />
          )}
          {readingAFile && (
            <PathField
              label="Archive to (after a successful run)"
              kind="folder"
              prompt="Choose where ingested files are moved"
              placeholder="/data/archive"
              value={draft.archive_to}
              onChange={(v) => onSourceChange({ archive_to: v })}
            />
          )}
          {needsCopybook && (
            <PathField
              label="Copybook"
              kind="file"
              prompt="Choose the COBOL copybook"
              placeholder="/data/customers.cpy"
              value={draft.copybook}
              onChange={(v) => onSourceChange({ copybook: v })}
            />
          )}
          {(needsCopybook || needsLayout) && (
            <label>
              Encoding
              <select
                value={encoding}
                onChange={(e) => onSourceChange({ encoding: e.target.value })}
              >
                <option value="ebcdic">ebcdic</option>
                <option value="ascii">ascii</option>
              </select>
              <small>
                What the bytes are. The wrong one produces rubbish, silently.
              </small>
            </label>
          )}
          {needsCopybook && encoding !== "ascii" && (
            <label>
              Code page
              <input
                placeholder="cp037"
                value={draft.code_page ?? "cp037"}
                onChange={(e) => onSourceChange({ code_page: e.target.value })}
              />
              <small>
                Which EBCDIC — it decides accented characters.
              </small>
            </label>
          )}
          {(needsCopybook || needsLayout) && encoding === "ascii" && (
            <label>
              Character set
              <select
                value={draft.ascii_charset ?? "ascii"}
                onChange={(e) => onSourceChange({ ascii_charset: e.target.value })}
              >
                <option value="ascii">ascii</option>
                <option value="latin1">latin1</option>
                <option value="windows-1252">windows-1252</option>
              </select>
              <small>
                Which ASCII. Accented characters read as rubbish under the
                wrong one.
              </small>
            </label>
          )}
          {(needsCopybook || needsLayout) && (
            <label>
              Record format
              <select
                value={draft.record_format ?? "fixed"}
                onChange={(e) => onSourceChange({ record_format: e.target.value })}
              >
                <option value="fixed">fixed (F/FB)</option>
                <option value="rdw">variable, record descriptor (V)</option>
                <option value="bdw">variable, blocked (VB)</option>
              </select>
              <small>
                How records are framed — separate from the encoding.
              </small>
            </label>
          )}
        </div>

        {readingAStream && (
          <div className="layout-editor">
            <p className="eyebrow" style={{ marginBottom: 6 }}>Columns</p>
            <p className="status-text" style={{ margin: "0 0 10px", fontWeight: 400 }}>
              A run never reads a topic to discover its columns — its schema is
              what the contract declares, in this order. Read schema takes a
              bounded sample of the topic, the way the run reads it, and fills
              this list with the keys the messages carry; what stays here is the
              schema, and the classifier sees the sample.
            </p>
            <table className="layout-table">
              <thead><tr><th>Column</th><th /></tr></thead>
              <tbody>
                {(draft.fields ?? []).map((f: any, i: number) => (
                  <tr key={i}>
                    <td>
                      <input
                        value={f.name ?? ""}
                        placeholder="card_number"
                        aria-label={`column ${i + 1}`}
                        onChange={(e) => onSourceChange({
                          fields: (draft.fields ?? []).map((x: any, j: number) =>
                            j === i ? { ...x, name: e.target.value } : x),
                        } as never)}
                      />
                    </td>
                    <td>
                      <button
                        className="link-button"
                        onClick={() => onSourceChange({
                          fields: (draft.fields ?? []).filter((_: any, j: number) => j !== i),
                        } as never)}
                      >
                        Remove
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
            <button
              className="secondary-button"
              onClick={() => onSourceChange({
                fields: [...(draft.fields ?? []),
                         { name: "", type: "string", nullable: true }],
              } as never)}
            >
              Add column
            </button>
            {(draft.fields ?? []).length === 0 && (
              <p className="status-text" style={{ marginBottom: 0 }}>
                No columns yet. A stream contract needs them named.
              </p>
            )}
          </div>
        )}

        {needsLayout && (
          <div className="layout-editor">
            <p className="eyebrow" style={{ marginBottom: 6 }}>Layout</p>
            <p className="status-text" style={{ margin: "0 0 10px" }}>
              Where each column sits in the record. Positions count from 1 and
              include both ends, so 1&nbsp;to&nbsp;10 is ten characters. Bytes
              nobody names are skipped; overlapping columns are refused.
            </p>
            <table className="layout-table">
              <thead>
                <tr><th>Column</th><th>From</th><th>To</th><th /></tr>
              </thead>
              <tbody>
                {layout.map((f: any, i: number) => (
                  <tr key={i}>
                    <td>
                      <input
                        value={f.name ?? ""}
                        placeholder="first_name"
                        onChange={(e) => onSourceChange({
                          layout: layout.map((x: any, j: number) =>
                            j === i ? { ...x, name: e.target.value } : x),
                        })}
                      />
                    </td>
                    <td>
                      <input
                        type="number" min={1} value={f.start ?? ""}
                        onChange={(e) => onSourceChange({
                          layout: layout.map((x: any, j: number) =>
                            j === i ? { ...x, start: Number(e.target.value) } : x),
                        })}
                      />
                    </td>
                    <td>
                      <input
                        type="number" min={1} value={f.end ?? ""}
                        onChange={(e) => onSourceChange({
                          layout: layout.map((x: any, j: number) =>
                            j === i ? { ...x, end: Number(e.target.value) } : x),
                        })}
                      />
                    </td>
                    <td>
                      <button
                        className="link-button"
                        onClick={() => onSourceChange({
                          layout: layout.filter((_: any, j: number) => j !== i),
                        })}
                      >
                        remove
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
            <button
              className="secondary-button"
              onClick={() => {
                // The next column usually starts where the last one ended,
                // which is the whole point of a positional file.
                const last = layout[layout.length - 1];
                const start = last ? Number(last.end) + 1 : 1;
                onSourceChange({ layout: [...layout, { name: "", start, end: start }] });
              }}
            >
              Add column
            </button>
            {layout.length === 0 && (
              <p className="status-text" style={{ marginBottom: 0 }}>
                A positional file cannot be read without this.
              </p>
            )}
          </div>
        )}

        <div className="form-grid">
          {draft.source_format === "csv" && (
            <label>
              First line
              <select
                value={draft.source_no_header ? "data" : "header"}
                onChange={(e) =>
                  onSourceChange({ source_no_header: e.target.value === "data" })}
              >
                <option value="header">column names</option>
                <option value="data">data — no header row</option>
              </select>
              <small>
                Without a header, columns arrive as c1, c2… Rename them in the column mapping.
              </small>
            </label>
          )}
          {draft.source_format === "csv" && (
            <label>
              Delimiter
              <input
                maxLength={1}
                placeholder=","
                value={draft.source_delimiter ?? ""}
                onChange={(e) =>
                  onSourceChange({ source_delimiter: e.target.value || null })}
              />
              <small>One character. Empty means comma.</small>
            </label>
          )}
        </div>

        {tableNote && (
          <p className="inline-notice" style={{ margin: "14px 0 0" }}>
            {tableNote} — type the name instead. Listing a catalog is a separate
            permission from reading a table.
          </p>
        )}



        {(needsCopybook || needsLayout) && (
        <details className="disclosure">
          <summary>How the bytes are read</summary>
          <div className="disclosure-body">
            <p>
              Three separate questions, and getting any of them wrong produces a
              table that reads perfectly and is wrong from the first record.
            </p>
            <p>
              <strong>Encoding</strong> is what the bytes are. Reading EBCDIC as
              ASCII, or the reverse, succeeds and yields rubbish — nothing
              downstream catches it.
            </p>
            <p>
              <strong>Code page</strong> is which EBCDIC. It decides how accented
              characters come out, and only applies when the encoding is EBCDIC.
            </p>
            <p>
              <strong>Record format</strong> is how records are framed, which the
              encoding does not say: an EBCDIC file may be fixed, RDW or BDW. A
              variable-length file read as fixed divides evenly often enough to
              report success while every field is shifted.
            </p>
          </div>
        </details>

        )}

        {readingAFile && (
        <details className="disclosure">
          <summary>Why a file has no connection</summary>
          <div className="disclosure-body">
            <p>
              A connection exists to hold what is shared and secret: a host and a
              credential, used by many pipelines and rotated on its own schedule.
              A file path is none of those — it is not shared, not secret, and the
              contract writes it out inline regardless.
            </p>
            <p>
              Where files may be read from is set once, for the whole
              installation, with <code>ARTIO_BROWSE_ROOTS</code>. That is the part
              worth configuring; the individual path belongs to the job.
            </p>
          </div>
        </details>
        )}
      </div>

      <div className="panel">
        <header>
          <div>
            <span className="eyebrow">Databases</span>
            <h3>{dbConnections.length} connection{dbConnections.length === 1 ? "" : "s"}</h3>
            <p>One per database, not per table. Many pipelines share one.</p>
          </div>
          {canManage ? (
            <button className="secondary-button" onClick={() => setAdding((a) => !a)}>
              {adding ? "Cancel" : "New connection"}
            </button>
          ) : (
            <small className="status-text">
              Connections are managed by an administrator
            </small>
          )}
        </header>

        {adding && canManage && (
          <div className="panel-body">
            {error && <p className="form-error">{error}</p>}
            <div className="form-grid">
              {connField("name", "Name", "warehouse-dev")}
              <label>
                Engine
                <select
                  value={newConn.kind}
                  onChange={(e) => setNewConn({ ...newConn, kind: e.target.value })}
                >
                  {connectable.map((k) => (
                    <option key={k.kind} value={k.kind}>
                      {k.connector && k.describe ? `${k.kind} — ${k.describe}` : k.kind}
                    </option>
                  ))}
                </select>
              </label>
              <label>
                Environment
                <select
                  value={newConn.environment}
                  onChange={(e) => setNewConn({ ...newConn, environment: e.target.value })}
                >
                  <option value="dev">dev</option>
                  <option value="prod">prod</option>
                </select>
              </label>
              {newConnIsStream
                ? connField("brokers", "Brokers", "localhost:9092")
                : newConnIsConnector
                ? (
                  <>
                    <label>
                      Options
                      <textarea
                        rows={4}
                        value={optionsText}
                        placeholder={"host=hana.example:39041\nuser=ARTIO_READER\nschema=SAPABAP1"}
                        onChange={(e) => setOptionsText(e.target.value)}
                      />
                    </label>
                    {connField("dsn_ref", "Credential reference", "vault:secret/data/artio/hana#password")}
                    {connField("dsn_env", "Credential env var", "ARTIO_HANA_PASSWORD")}
                  </>
                )
                : (
                  <>
                    {connField("dsn_ref", "Credential reference", "vault:secret/data/artio/kyc#dsn")}
                    {connField("dsn_env", "DSN env var", "ARTIO_DSN_WAREHOUSE")}
                    {connField("dsn", "Literal DSN", "this session only")}
                  </>
                )}
            </div>

            {newConn.environment === "prod" && (
              <p className="inline-notice" style={{ margin: "14px 0 0" }}>
                Production source. Development with mocked data is the preferred
                posture; choosing otherwise is recorded on the connection.
              </p>
            )}

            <details className="disclosure">
              <summary>Why the DSN is not stored</summary>
              <div className="disclosure-body">
                <p>
                  Credentials are never written to disk. The store keeps the
                  environment variable <em>name</em>, mirroring <code>dsn_ref</code>{" "}
                  in the job contract — a plaintext password in a home directory
                  survives backups and is readable by anything running as that user.
                </p>
                <p>
                  A literal DSN is held in memory for this process only. The
                  connection survives a restart; its credential does not, and it
                  says so.
                </p>
              </div>
            </details>

            <footer>
              <button className="primary-button" onClick={saveConnection} disabled={!newConn.name}>
                Save connection
              </button>
            </footer>
          </div>
        )}

        {dbConnections.length === 0 ? (
          <div className="empty"><span>⛁</span><p>No database connections yet.</p></div>
        ) : (
          <div className="table-scroll">
            <table>
              <thead>
                <tr><th>Name</th><th>Engine</th><th>Env</th><th>Credential</th><th /></tr>
              </thead>
              <tbody>
                {dbConnections.map((c) => (
                  <tr key={c.name}>
                    <td><strong>{c.name}</strong></td>
                    <td className="mono">{c.kind}</td>
                    <td>
                      <span className={`status-text ${c.environment === "prod" ? "warning" : "muted"}`}>
                        {c.environment}
                      </span>
                    </td>
                    <td>
                      <span className={`verdict ${credClass(c.credential)}`}>
                        {c.credential ?? "—"}
                      </span>
                    </td>
                    <td>
                      <div className="inline-actions">
                        <button
                          className="link-button"
                          onClick={() => {
                            onSelect(c.name);
                            onSourceChange({ source_format: c.kind });
                          }}
                          disabled={selected === c.name}
                        >
                          {selected === c.name ? "Selected" : "Use"}
                        </button>
                        {canManage && (
                          <button
                            className="link-button link-danger"
                            onClick={() => removeConnection(c.name)}
                          >
                            Delete
                          </button>
                        )}
                      </div>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>

      {discovery && (
        <div className="panel">
          <header>
            <div>
              <span className="eyebrow">Schema</span>
              <h3>{discovery.columns.length} columns</h3>
            </div>
            <span className="status-text muted">
              {discovery.row_count} rows · {discovery.decoder}
            </span>
          </header>
          <div className="table-scroll">
            <table>
              <thead><tr><th>Column</th><th>Type</th><th>Nullable</th></tr></thead>
              <tbody>
                {discovery.fields.map((f) => (
                  <tr key={f.name}>
                    <td className="mono">{f.name}</td>
                    <td className="mono">{f.type}</td>
                    <td>{f.nullable ? "" : <span className="status-text muted">NOT NULL</span>}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          {discovery.warnings.map((w) => (
            <p className="inline-notice" style={{ margin: 0, padding: "12px 18px" }} key={w}>{w}</p>
          ))}
        </div>
      )}
    </div>
  );
}

const credClass = (c?: string) =>
  c === "resolved" ? "agree"
    : c === "env-missing" || c === "missing" ? "disagree"
    : c === "runtime" ? "names-only" : "none";
