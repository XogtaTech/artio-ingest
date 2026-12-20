import { Fragment, useEffect, useMemo, useRef, useState } from "react";
import {
  api,
  type CatalogRef, type Connection, type GenerateResult, type LoadMode,
  type OnboardColumn, type Onboarding, type OnboardingSummary, type OnboardTable,
  type OrchestraState, type PipelineRun, type Region, type SourceKind, type TableRef,
} from "../api";

/** A whole schema at once.
 *
 * Everything a contract says that can be read from the source, or set once for
 * the platform, is filled in here. What is left for a person is what only a
 * person can say: what each column holds, what identifies a row, and which
 * column says a row changed. Each of those arrives proposed, with the reason it
 * was proposed beside it, and a table becomes a draft only once someone has
 * confirmed it.
 */
export function OnboardPage({
  connections, kinds, regions, onGenerated, onPrimary,
}: {
  connections: Connection[];
  kinds: SourceKind[];
  regions: Region[];
  onGenerated: () => void;
  onPrimary: (p: { label: string; run: () => void; off: boolean } | null) => void;
}) {
  const [current, setCurrent] = useState<Onboarding | null>(null);
  const [past, setPast] = useState<OnboardingSummary[]>([]);
  const [error, setError] = useState<string | null>(null);

  // The start form.
  const databases = useMemo(
    () => new Set(kinds.filter((k) => k.category === "database").map((k) => k.kind)), [kinds]);
  const dbConnections = connections.filter((c) => databases.has(c.kind));
  const [conn, setConn] = useState("");
  const [tables, setTables] = useState<TableRef[]>([]);
  const [tablesNote, setTablesNote] = useState<string | null>(null);
  // null until chosen: "" is a real schema — SQLite's tables have none.
  const [schema, setSchema] = useState<string | null>(null);
  const [picked, setPicked] = useState<Set<string>>(new Set());
  const [chosenRegions, setChosenRegions] = useState<string[]>([]);
  const [catalog, setCatalog] = useState("");
  const [namespace, setNamespace] = useState("raw");
  const [prefix, setPrefix] = useState("");
  const [landed, setLanded] = useState("");
  const [subjectType, setSubjectType] = useState("customer");
  const [pattern, setPattern] = useState("");
  const [schedule, setSchedule] = useState("");
  const [orch, setOrch] = useState<OrchestraState | null>(null);
  const [runs, setRuns] = useState<Record<string, PipelineRun>>({});
  const [handing, setHanding] = useState<string | null>(null);
  const [handed, setHanded] = useState<string | null>(null);
  useEffect(() => { api.orchestra().then(setOrch).catch(() => setOrch(null)); }, []);
  const [starting, setStarting] = useState(false);

  // The review.
  const [open, setOpen] = useState<string | null>(null);
  const [saving, setSaving] = useState<string | null>(null);
  const [writeTo, setWriteTo] = useState(() => window.localStorage.getItem("artio.contractDir") ?? "");
  const [generating, setGenerating] = useState(false);
  const [generated, setGenerated] = useState<GenerateResult | null>(null);
  const [filter, setFilter] = useState<"all" | "attention" | "confirmed">("all");

  // Set in the effect, not only at creation: React's development mode mounts,
  // unmounts and mounts again, and a flag cleared by that first unmount and
  // never set back made every poll's answer be thrown away.
  const alive = useRef(true);
  useEffect(() => { alive.current = true; return () => { alive.current = false; }; }, []);

  const [catalogs, setCatalogs] = useState<CatalogRef[]>([]);
  useEffect(() => { api.catalogs().then(setCatalogs).catch(() => setCatalogs([])); }, []);

  const loadPast = () => api.onboardings().then(setPast).catch(() => setPast([]));
  useEffect(() => { loadPast(); }, []);

  useEffect(() => {
    if (!conn) { setTables([]); setSchema(null); return; }
    setTablesNote("Reading the tables…");
    api.connectionTables(conn).then((r) => {
      setTables(r.tables.filter((t) => t.kind === "table"));
      setTablesNote(r.listable ? null : `This account cannot list tables: ${r.detail}`);
      const schemas = [...new Set(r.tables.map((t) => t.schema))];
      setSchema(schemas.length === 1 ? schemas[0] : null);
    }).catch((e) => setTablesNote(String(e instanceof Error ? e.message : e)));
  }, [conn]);

  const schemas = useMemo(() => {
    const m = new Map<string, number>();
    for (const t of tables) m.set(t.schema, (m.get(t.schema) ?? 0) + 1);
    return [...m.entries()].sort((a, b) => a[0].localeCompare(b[0]));
  }, [tables]);
  const inSchema = tables.filter((t) => t.schema === schema);
  useEffect(() => { setPicked(new Set()); setPattern(""); }, [schema, conn]);

  /** A glob over table names: "pg_*" picks a family of tables in one go,
   *  which is what a schema shared by several systems needs. */
  function pickMatching(glob: string) {
    setPattern(glob);
    if (!glob.trim()) { setPicked(new Set()); return; }
    // nosemgrep: javascript.lang.security.audit.detect-non-literal-regexp.detect-non-literal-regexp -- every regex metacharacter is escaped; only * expands
    const re = new RegExp("^" + glob.trim().split("*").map((p) =>
      p.replace(/[.+?^${}()|[\]\\]/g, "\\$&")).join(".*") + "$", "i");
    setPicked(new Set(inSchema.filter((t) => re.test(t.name)).map((t) => t.qualified)));
  }

  // Proposing runs on the server, table by table; this follows it.
  useEffect(() => {
    if (!current || current.status !== "proposing") return;
    const t = window.setTimeout(async () => {
      try {
        const next = await api.onboarding(current.id);
        if (alive.current) setCurrent(next);
        if (next.status !== "proposing") loadPast();
      } catch (e) { if (alive.current) setError(String(e instanceof Error ? e.message : e)); }
    }, 1500);
    return () => window.clearTimeout(t);
  }, [current]);

  async function start() {
    if (!conn || schema === null) {
      setError("Choose a connection and a schema first.");
      return;
    }
    setStarting(true); setError(null); setGenerated(null);
    try {
      const s = await api.startOnboarding({
        connection: conn, schema: schema ?? "", tables: [...picked], regions: chosenRegions,
        catalog: catalog || null, namespace, name_prefix: prefix,
        landed_prefix: landed || null, subject_type: subjectType || "subject",
        schedule: schedule.trim() || null,
      });
      setCurrent(await api.onboarding(s.id));
      loadPast();
    } catch (e) { setError(String(e instanceof Error ? e.message : e)); }
    finally { setStarting(false); }
  }

  async function resume(id: string) {
    setError(null); setGenerated(null);
    try { setCurrent(await api.onboarding(id)); } catch (e) { setError(String(e instanceof Error ? e.message : e)); }
  }

  async function forget(id: string) {
    if (!window.confirm("Forget this review? Drafts it generated are kept.")) return;
    try {
      await api.deleteOnboarding(id);
      if (current?.id === id) setCurrent(null);
      loadPast();
    } catch (e) { setError(String(e instanceof Error ? e.message : e)); }
  }

  /** One edit, sent at once: the server recomputes what needs attention, and
   *  an edit to a confirmed table takes the confirmation away there, not here. */
  async function review(t: OnboardTable, patch: {
    keys?: string[]; delta?: string | null; load_mode?: LoadMode | null;
    columns?: OnboardColumn[]; acknowledge_downgrade?: string[]; confirm?: boolean;
  }) {
    if (!current || !t.decision) return;
    setSaving(t.table); setError(null);
    try {
      const next = await api.reviewTable(current.id, t.table, {
        keys: patch.keys ?? t.decision.keys,
        delta: patch.delta === undefined ? t.decision.delta : patch.delta,
        // A changed key or delta re-derives the load unless the reviewer set it.
        load_mode: patch.load_mode !== undefined ? patch.load_mode
          : (patch.keys || patch.delta !== undefined) ? null : t.decision.load_mode,
        columns: patch.columns,
        acknowledge_downgrade: patch.acknowledge_downgrade,
        confirm: patch.confirm ?? false,
      });
      setCurrent((c) => c && ({ ...c, tables: c.tables.map((x) => x.table === t.table ? next : x) }));
    } catch (e) { setError(String(e instanceof Error ? e.message : e)); }
    finally { setSaving(null); }
  }

  const ready = (current?.tables ?? []).filter((t) => t.decision);
  const confirmed = ready.filter((t) => t.status === "confirmed" || t.status === "generated");
  const clean = ready.filter((t) => t.status === "proposed"
    && !(t.attention ?? []).length && !(t.blocking ?? []).length);
  const failed = (current?.tables ?? []).filter((t) => t.status === "failed");
  const proposing = (current?.tables ?? []).filter((t) => t.status === "proposing");

  async function confirmClean() {
    for (const t of clean) {
      await review(t, { confirm: true });
    }
  }

  async function generate() {
    if (!current) return;
    if (!confirmed.length) {
      setError("Nothing is confirmed yet. Confirm a table's keys, delta and classification first.");
      return;
    }
    setGenerating(true); setError(null);
    try {
      const r = await api.generateOnboarding(current.id, { write_to: writeTo || null });
      setGenerated(r);
      if (writeTo) window.localStorage.setItem("artio.contractDir", writeTo);
      setCurrent(await api.onboarding(current.id));
      onGenerated();
    } catch (e) { setError(String(e instanceof Error ? e.message : e)); }
    finally { setGenerating(false); }
  }

  const generatedOk = ready.filter((t) => t.status === "generated" && t.generated?.ok);
  const registered = ready.filter((t) => t.registered);

  async function refreshRuns(id = current?.id) {
    if (!id) return;
    try { setRuns((await api.onboardingRuns(id)).runs); } catch { /* shown on the next press */ }
  }
  useEffect(() => { if (current && registered.length) refreshRuns(current.id); }, [current?.id, registered.length]);
  // While anything runs, follow it.
  const running = Object.values(runs).some((r) => r.status === "RUNNING" || r.status === "QUEUED" || r.status === "PENDING");
  useEffect(() => {
    if (!running) return;
    const t = window.setTimeout(() => refreshRuns(), 3000);
    return () => window.clearTimeout(t);
  }, [runs, running]);

  async function registerAll() {
    if (!current) return;
    setHanding("register"); setError(null); setHanded(null);
    try {
      const r = await api.registerOnboarding(current.id);
      const bad = r.results.filter((x) => !x.ok);
      setHanded(`${r.registered} pipeline${r.registered === 1 ? "" : "s"} registered in Artio Orchestra`
        + (bad.length ? `; ${bad.length} not: ${bad.map((b) => `${b.table} (${b.error})`).join("; ")}` : "."));
      setCurrent(await api.onboarding(current.id));
    } catch (e) { setError(String(e instanceof Error ? e.message : e)); }
    finally { setHanding(null); }
  }

  async function runAll() {
    if (!current) return;
    setHanding("run"); setError(null); setHanded(null);
    try {
      const r = await api.runOnboarding(current.id);
      setHanded(`${r.requested} run${r.requested === 1 ? "" : "s"} requested from Artio Orchestra.`);
      await refreshRuns(current.id);
      // Runs are queued, not instant; ask again shortly even if none shows yet.
      window.setTimeout(() => refreshRuns(current.id), 2500);
    } catch (e) { setError(String(e instanceof Error ? e.message : e)); }
    finally { setHanding(null); }
  }

  // The topbar's one action follows where this page is. Handed over only when
  // its label or state changes: a new object on every render would re-render
  // the app, which re-renders this page, which hands over a new object.
  const primaryLabel = !current
    ? (starting ? "Reading…" : "Propose tables")
    : generating ? "Generating…"
      : `Generate ${confirmed.length} draft${confirmed.length === 1 ? "" : "s"}`;
  const primaryOff = !current ? starting : generating || current.status === "proposing";
  const runPrimary = useRef<() => void>(() => {});
  runPrimary.current = !current ? start : generate;
  useEffect(() => {
    onPrimary({ label: primaryLabel, off: primaryOff, run: () => runPrimary.current() });
  }, [primaryLabel, primaryOff]);
  useEffect(() => () => onPrimary(null), []);

  const shown = ready.filter((t) =>
    filter === "all" ? true
      : filter === "confirmed" ? t.status === "confirmed" || t.status === "generated"
        : t.status === "proposed" && ((t.attention ?? []).length > 0 || (t.blocking ?? []).length > 0));

  return (
    <div className="page-stack">
      <div className="intro-row">
        <div>
          <h2>Onboard a schema</h2>
          <p>
            Every table in a schema proposed at once. You confirm three things per
            table: what its columns hold, what identifies a row, and which column
            says a row changed. Everything else is read from the source or set
            once below.
          </p>
        </div>
      </div>

      {error && <p className="form-error" role="alert" style={{ margin: 0 }}>{error}</p>}

      {!current && (
        <>
          <div className="authoring-panel">
            <header>
              <div>
                <span className="eyebrow">Reads from</span>
                <h3>A database schema</h3>
              </div>
            </header>
            <div className="form-grid">
              <label>
                Connection
                <select value={conn} onChange={(e) => setConn(e.target.value)}>
                  <option value="">— choose —</option>
                  {dbConnections.map((c) => (
                    <option key={c.name} value={c.name}>{c.name} · {c.kind} · {c.environment}</option>
                  ))}
                </select>
                {!dbConnections.length && <small>No database connections yet. Add one on the Sources page.</small>}
              </label>
              <label>
                Schema
                <select value={schema === null ? NO_SCHEMA : schema}
                  onChange={(e) => setSchema(e.target.value === NO_SCHEMA ? null : e.target.value)}
                  disabled={!schemas.length}>
                  <option value={NO_SCHEMA}>— choose —</option>
                  {schemas.map(([s, n]) => <option key={s} value={s}>{s || "(default)"} · {n} tables</option>)}
                </select>
                {tablesNote && <small>{tablesNote}</small>}
              </label>
            </div>
            {schema !== null && inSchema.length > 0 && (
              <details className="disclosure" open>
                <summary>
                  {picked.size ? `${picked.size} of ${inSchema.length} tables chosen` : `All ${inSchema.length} tables`}
                </summary>
                <div className="disclosure-body">
                  <label style={{ maxWidth: 320 }}>
                    Tables matching
                    <input aria-label="Tables matching" value={pattern} placeholder="e.g. pg_*"
                      onChange={(e) => pickMatching(e.target.value)} />
                  </label>
                  <div className="pills">
                    {inSchema.map((t) => (
                      <button key={t.qualified} className="pill" aria-pressed={picked.has(t.qualified)}
                        onClick={() => setPicked((p) => {
                          const n = new Set(p);
                          if (n.has(t.qualified)) n.delete(t.qualified); else n.add(t.qualified);
                          return n;
                        })}>
                        {t.name}
                      </button>
                    ))}
                  </div>
                  <small className="status-text muted">None chosen means every table in the schema.</small>
                </div>
              </details>
            )}
          </div>

          <div className="authoring-panel">
            <header>
              <div>
                <span className="eyebrow">Set once</span>
                <h3>What every table shares</h3>
              </div>
            </header>
            <div className="form-grid">
              <label>
                Catalog
                <select value={catalog} onChange={(e) => setCatalog(e.target.value)}>
                  <option value="">— choose —</option>
                  {catalogs.map((c) => <option key={c.name} value={c.name}>{c.name} · {c.provider}</option>)}
                </select>
              </label>
              <label>
                Namespace
                <input value={namespace} onChange={(e) => setNamespace(e.target.value)} placeholder="raw" />
                <small>Each table lands as {namespace || "raw"}.&lt;table&gt;.</small>
              </label>
              <label>
                Pipeline name prefix
                <input value={prefix} onChange={(e) => setPrefix(e.target.value)} placeholder="kyc-" />
              </label>
              <label>
                Landing prefix
                <input value={landed} onChange={(e) => setLanded(e.target.value)}
                  placeholder="s3://warehouse/landed (empty: the catalog's)" />
              </label>
              <label>
                Schedule (cron, UTC)
                <input value={schedule} onChange={(e) => setSchedule(e.target.value)} placeholder="empty: run on request" />
                <small>Every job this onboarding registers in Orchestra runs on it.</small>
              </label>
              <label>
                Encryption subject
                <input value={subjectType} onChange={(e) => setSubjectType(e.target.value)} placeholder="customer, patient…" />
                <small>Whose key an encrypted value is under, keyed by the row's key column.</small>
              </label>
            </div>
            <div className="panel-body">
              <span className="eyebrow">Regions the classifier knows</span>
              <div className="pills">
                {regions.filter((r) => r.code !== "GLOBAL").map((r) => (
                  <button key={r.code} className="pill" aria-pressed={chosenRegions.includes(r.code)}
                    onClick={() => setChosenRegions((rs) => rs.includes(r.code)
                      ? rs.filter((x) => x !== r.code) : [...rs, r.code])}>
                    {r.name}
                  </button>
                ))}
              </div>
            </div>
          </div>

          {past.length > 0 && (
            <div className="authoring-panel">
              <header><div><span className="eyebrow">Earlier</span><h3>Reviews in progress</h3></div></header>
              <div className="table-scroll">
                <table>
                  <thead><tr><th>Schema</th><th>Connection</th><th>Tables</th><th>Started</th><th /></tr></thead>
                  <tbody>
                    {past.map((o) => (
                      <tr key={o.id}>
                        <td className="mono">{o.schema}</td>
                        <td>{o.connection}</td>
                        <td>{o.tables} · {Object.entries(o.counts).map(([k, v]) => `${v} ${k}`).join(", ")}</td>
                        <td>{new Date(o.created_at).toLocaleString()}{o.created_by ? ` · ${o.created_by}` : ""}</td>
                        <td className="inline-actions">
                          <button className="link-button" onClick={() => resume(o.id)}>Open</button>
                          <button className="link-button" onClick={() => forget(o.id)}>Forget</button>
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </div>
          )}
        </>
      )}

      {current && (
        <>
          <div className="authoring-panel">
            <header>
              <div>
                <span className="eyebrow">{current.connection}</span>
                <h3>{current.schema} · {current.tables.length} tables</h3>
                <p role="status">
                  {current.status === "proposing"
                    ? `Proposing… ${current.tables.length - proposing.length} of ${current.tables.length} read`
                    : `${confirmed.length} confirmed · ${clean.length} ready to confirm · `
                      + `${ready.length - confirmed.length - clean.length} need a decision`
                      + (failed.length ? ` · ${failed.length} could not be read` : "")}
                </p>
              </div>
              <div className="inline-actions">
                <button className="secondary-button" onClick={() => { setCurrent(null); setGenerated(null); }}>
                  Back
                </button>
              </div>
            </header>
            {current.detail && <p className="inline-notice" style={{ margin: "0 18px 12px" }}>{current.detail}</p>}
            {current.status === "failed" && !current.detail && (
              <p className="inline-notice error">This review could not start.</p>
            )}
            <div className="panel-body inline-actions">
              <div className="pills" role="group" aria-label="Show">
                {(["all", "attention", "confirmed"] as const).map((f) => (
                  <button key={f} className="pill" aria-pressed={filter === f} onClick={() => setFilter(f)}>
                    {f === "all" ? "All" : f === "attention" ? "Needs a decision" : "Confirmed"}
                  </button>
                ))}
              </div>
              <button className="secondary-button" disabled={!clean.length || !!saving}
                onClick={confirmClean}
                title="Tables whose keys came from a primary key or unique constraint, with a delta column or a full snapshot, and nothing flagged. Each is confirmed in your name.">
                Confirm {clean.length} with nothing to resolve
              </button>
              <label style={{ minWidth: 280 }}>
                <small>Write contracts to (optional)</small>
                <input value={writeTo} onChange={(e) => setWriteTo(e.target.value)} placeholder="a folder, e.g. ~/contracts" />
              </label>
            </div>
          </div>

          {generated && (
            <div className={`inline-notice${generated.failed ? " error" : ""}`} role="status">
              {generated.generated} draft{generated.generated === 1 ? "" : "s"} generated and valid
              {generated.failed ? `, ${generated.failed} not:` : "."} They are on the Pipelines page.
              {generated.results.filter((r) => !r.ok).map((r) => (
                <div key={r.table} className="mono">
                  {r.table}: {r.error ?? String(r.validation?.detail ?? "does not validate")}
                </div>
              ))}
            </div>
          )}

          {generatedOk.length > 0 && (
            <div className="authoring-panel">
              <header>
                <div>
                  <span className="eyebrow">Artio Orchestra</span>
                  <h3>{registered.length} of {generatedOk.length} generated pipelines registered</h3>
                  <p>
                    {orch?.configured
                      ? `Each becomes a job in ${orch.project} on ${orch.environment}. A table with a delta column runs incrementally: its first run is the full load, every later one the rows past the watermark.`
                      : `Orchestra is not configured for this API${orch?.missing.length ? ` (set ${orch.missing.join(", ")})` : ""}.`}
                  </p>
                </div>
                <div className="inline-actions">
                  <button className="secondary-button" disabled={!orch?.configured || !!handing}
                    onClick={registerAll}>
                    {handing === "register" ? "Registering…" : registered.length ? "Register again" : "Register in Orchestra"}
                  </button>
                  <button className="secondary-button" disabled={!orch?.configured || !registered.length || !!handing}
                    onClick={runAll}>
                    {handing === "run" ? "Requesting…" : `Run ${registered.length} now`}
                  </button>
                  <button className="link-button" disabled={!registered.length} onClick={() => refreshRuns()}>refresh</button>
                </div>
              </header>
              {handed && <p className="inline-notice" role="status" style={{ margin: "0 18px 12px" }}>{handed}</p>}
            </div>
          )}

          <div className="authoring-panel">
            <div className="table-scroll">
              <table className="onboard-table">
                <thead>
                  <tr>
                    <th>Table</th>
                    <th>Key</th>
                    <th>Delta</th>
                    <th>Load</th>
                    <th>Protected</th>
                    <th>Status</th>
                    {registered.length > 0 && <th>Last run</th>}
                  </tr>
                </thead>
                <tbody>
                  {current.status === "proposing" && proposing.map((t) => (
                    <tr key={t.table}><td className="mono">{t.table}</td><td colSpan={5} className="status-text muted">reading…</td></tr>
                  ))}
                  {failed.map((t) => (
                    <tr key={t.table} className="row-warn">
                      <td className="mono">{t.table}</td>
                      <td colSpan={5} className="status-text error">{t.error}</td>
                    </tr>
                  ))}
                  {shown.map((t) => (
                    <TableRow key={t.table} t={t} run={registered.length > 0 ? (runs[t.table] ?? null) : undefined}
                      open={open === t.table} busy={saving === t.table}
                      onToggle={() => setOpen(open === t.table ? null : t.table)}
                      onReview={(patch) => review(t, patch)} />
                  ))}
                </tbody>
              </table>
            </div>
          </div>
        </>
      )}
    </div>
  );
}

const NO_SCHEMA = "\u0001none";

const MODES = ["none", "mask", "pseudonymize", "fpe", "encrypt", "vault-token"];

function TableRow({ t, run, open, busy, onToggle, onReview }: {
  t: OnboardTable;
  /** undefined: no column; null: registered column, no run yet. */
  run?: PipelineRun | null;
  open: boolean;
  busy: boolean;
  onToggle: () => void;
  onReview: (patch: { keys?: string[]; delta?: string | null; load_mode?: LoadMode | null;
                      columns?: OnboardColumn[]; acknowledge_downgrade?: string[];
                      confirm?: boolean }) => void;
}) {
  const dec = t.decision!;
  const fields = t.fields ?? [];
  const protectedCount = dec.columns.filter((c) => c.mode !== "none").length;
  const done = t.status === "confirmed" || t.status === "generated";
  const needs = [...(t.blocking ?? []), ...(t.attention ?? [])];
  const candidates = t.delta?.candidates ?? [];
  const otherCols = fields.filter((f) => !candidates.some((c) => c.column === f.name));

  function setColumn(name: string, patch: Partial<OnboardColumn> | null) {
    let cols = dec.columns.filter((c) => c.name !== name);
    if (patch) {
      const prev = dec.columns.find((c) => c.name === name)
        ?? { name, class: "pii", mode: "none", classified_by: "reviewer" };
      const next: OnboardColumn = { ...prev, ...patch };
      // The per-mode settings follow the mode, as on the Classify screen.
      delete next.tweak_scope; delete next.mask_keep_last;
      delete next.subject_column; delete next.subject_type; delete next.determinism;
      if (next.mode === "fpe") next.tweak_scope = prev.tweak_scope ?? "column";
      if (next.mode === "pseudonymize") next.tweak_scope = prev.tweak_scope ?? "dataset";
      if (next.mode === "mask") next.mask_keep_last = prev.mask_keep_last ?? 4;
      if (next.mode === "encrypt") {
        next.subject_column = prev.subject_column ?? (dec.keys.length === 1 ? dec.keys[0] : "");
        next.subject_type = prev.subject_type ?? "subject";
        next.determinism = "subject";
      }
      if (patch.subject_column !== undefined) next.subject_column = patch.subject_column;
      cols = [...cols, next].sort((a, b) =>
        fields.findIndex((f) => f.name === a.name) - fields.findIndex((f) => f.name === b.name));
    }
    onReview({ columns: cols });
  }

  return (
    <Fragment>
      <tr className={needs.length && !done ? "row-warn" : undefined} aria-busy={busy}>
        <td>
          <button className="link-button mono" aria-expanded={open} onClick={onToggle}>
            {open ? "▾" : "▸"} {t.table}
          </button>
          <small className="status-text muted">→ {t.dest_table} · {t.name}</small>
        </td>
        <td>
          <div className="pills">
            {dec.keys.map((k) => (
              <span key={k} className="pill" data-locked="true">
                {k}
                <button className="link-button" aria-label={`Remove ${k} from the key`}
                  onClick={() => onReview({ keys: dec.keys.filter((x) => x !== k) })}>×</button>
              </span>
            ))}
            <select aria-label={`Add a key column to ${t.table}`} value=""
              onChange={(e) => e.target.value && onReview({ keys: [...dec.keys, e.target.value] })}>
              <option value="">{dec.keys.length ? "+ column" : "choose key…"}</option>
              {fields.filter((f) => !dec.keys.includes(f.name)).map((f) => (
                <option key={f.name} value={f.name}>{f.name}</option>
              ))}
            </select>
          </div>
          <small className="status-text muted">{t.keys?.basis === "primary key" || t.keys?.basis?.startsWith("unique")
            ? `from the ${t.keys.basis}` : t.keys?.note}</small>
          {(t.keys?.alternatives ?? []).map((alt) => (
            <button key={alt.join(",")} className="link-button" onClick={() => onReview({ keys: alt })}>
              use {alt.join(", ")}
            </button>
          ))}
        </td>
        <td>
          <select aria-label={`Delta column for ${t.table}`} value={dec.delta ?? ""}
            onChange={(e) => onReview({ delta: e.target.value || null })}>
            <option value="">none — read it whole</option>
            {candidates.map((c) => (
              <option key={c.column} value={c.column}>{c.column}{c.score >= 3 ? " ★" : ""}</option>
            ))}
            {otherCols.length > 0 && (
              <optgroup label="Other columns">
                {otherCols.map((f) => <option key={f.name} value={f.name}>{f.name}</option>)}
              </optgroup>
            )}
          </select>
          <small className="status-text muted">
            {dec.delta ? candidates.find((c) => c.column === dec.delta)?.basis ?? "chosen by the reviewer"
              : candidates.length ? `${candidates.length} possible` : "no time or version column"}
          </small>
        </td>
        <td>
          <select aria-label={`Load for ${t.table}`} value={dec.load_mode}
            onChange={(e) => onReview({ load_mode: e.target.value as LoadMode })}>
            <option value="upsert">upsert</option>
            <option value="append">append</option>
            <option value="snapshot">daily snapshot</option>
          </select>
          <small className="status-text muted">{t.load?.explained}</small>
        </td>
        <td>
          <button className="link-button" onClick={onToggle}>
            {protectedCount} protected · {dec.columns.length} classified
          </button>
          <small className="status-text muted">{fields.length} columns · {t.rows_sampled} rows sampled</small>
        </td>
        <td>
          {done ? (
            <>
              <span className="status-text success">{t.status === "generated" ? "Generated" : "Confirmed"}</span>
              <small className="status-text muted">{t.confirmed_by}</small>
            </>
          ) : (
            <button className="secondary-button" disabled={busy || (t.blocking ?? []).length > 0}
              title={(t.blocking ?? []).join("; ") || "Confirm the key, delta, load and classification as shown"}
              onClick={() => onReview({ confirm: true })}>
              Confirm
            </button>
          )}
          {!done && needs.length > 0 && (
            <ul className="attention-list">
              {needs.map((n) => <li key={n}><small className="status-text warning">{n}</small></li>)}
            </ul>
          )}
        </td>
        {run !== undefined && (
          <td>
            {!t.registered ? <span className="status-text muted">not registered</span>
              : !run ? <span className="status-text muted">no run yet</span>
                : (
                  <>
                    <span className={`status-text ${run.status === "SUCCESS" ? "success" : run.status === "FAILED" ? "error" : "muted"}`}>
                      {run.status.toLowerCase()}
                    </span>
                    <small className="status-text muted">
                      {run.rows != null ? `${run.rows} rows read · ` : ""}{new Date(run.started_at).toLocaleTimeString()}
                    </small>
                    {run.delivery?.rows_must_not_be_resent && run.status !== "SUCCESS" && (
                      // The rows are in the destination; what failed came after them.
                      <small className="status-text warning" title={run.delivery.guidance ?? undefined}>
                        rows committed — do not resend · checkpoint {run.delivery.checkpoint} · evidence {run.delivery.evidence}
                      </small>
                    )}
                    {(run.dq ?? []).filter((d) => d.verdict !== "pass").map((d) => (
                      <small key={d.check} className={`status-text ${d.verdict === "fail" ? "error" : d.verdict === "not_applicable" ? "muted" : "warning"}`}
                        title={d.detail}>
                        {d.check}: {d.verdict.replace("_", " ")}{d.reason ? ` (${d.reason.replace(/_/g, " ")})` : ""}
                      </small>
                    ))}
                  </>
                )}
            {t.registered && <small className="status-text muted">{t.registered.incremental ? "incremental" : "full each run"}</small>}
          </td>
        )}
      </tr>
      {open && (
        <tr className="onboard-detail">
          <td colSpan={run !== undefined ? 7 : 6}>
            <p className="status-text muted" style={{ marginTop: 0 }}>
              The classifier proposes; it never decides. A column the sample did not
              show as sensitive can still be: add it below.
            </p>
            <table>
              <thead><tr><th>Column</th><th>Type</th><th>Found</th><th>Class</th><th>Protection</th><th /></tr></thead>
              <tbody>
                {fields.map((f) => {
                  const c = dec.columns.find((x) => x.name === f.name);
                  const p = (t.classification ?? []).find((x) => x.column === f.name);
                  return (
                    <tr key={f.name}>
                      <td className="mono">{f.name}{dec.keys.includes(f.name) ? " 🔑" : ""}{dec.delta === f.name ? " ⟳" : ""}</td>
                      <td className="mono">{f.type}</td>
                      <td>
                        {p?.entity ? <span className="mono">{p.entity} <small>{p.basis}</small></span>
                          : <span className="status-text muted">—</span>}
                        {p?.free_text && <small className="status-text muted"> · free text: values the sample missed may hide here</small>}
                      </td>
                      <td>
                        {c ? (
                          <select aria-label={`Class for ${f.name}`} value={c.class}
                            onChange={(e) => setColumn(f.name, { class: e.target.value })}>
                            <option value="pii">pii</option>
                            <option value="pci">pci</option>
                          </select>
                        ) : (
                          <button className="link-button" onClick={() => setColumn(f.name, { class: "pii", mode: "none" })}>
                            classify…
                          </button>
                        )}
                      </td>
                      <td className="inline-actions">
                        {c && (
                          <select aria-label={`Protection for ${f.name}`} value={c.mode}
                            onChange={(e) => setColumn(f.name, { mode: e.target.value })}>
                            {MODES.map((m) => <option key={m} value={m}>{m}</option>)}
                          </select>
                        )}
                        {c?.class === "pci" && c.mode === "fpe" && (c.acknowledged_by
                          ? <small className="status-text warning">not PCI-descoped · acknowledged by {c.acknowledged_by}</small>
                          : <button className="link-button"
                              title="Without a licensed vault a card number can only be FPE-protected, which is reversible with the key and does not take the column out of PCI scope. This records that you accept that, in your name."
                              onClick={() => onReview({ acknowledge_downgrade: [f.name] })}>
                              acknowledge: not PCI-descoped
                            </button>)}
                        {c?.mode === "encrypt" && (
                          <select aria-label={`Subject column for ${f.name}`} value={c.subject_column ?? ""}
                            onChange={(e) => setColumn(f.name, { subject_column: e.target.value })}>
                            <option value="">subject column…</option>
                            {fields.filter((x) => x.name !== f.name).map((x) => (
                              <option key={x.name} value={x.name}>{x.name}</option>
                            ))}
                          </select>
                        )}
                      </td>
                      <td>
                        {c && (
                          <button className="link-button" onClick={() => setColumn(f.name, null)}>not sensitive</button>
                        )}
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
            {(t.warnings ?? []).map((w) => <p key={w} className="inline-notice">{w}</p>)}
          </td>
        </tr>
      )}
    </Fragment>
  );
}
