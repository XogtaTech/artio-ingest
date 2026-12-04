import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import {
  api, emptyDraft,
  type ClassifyResult, type Connection, type ContractResult,
  type Discovery, type Draft, type Licence, type Region,
} from "./api";
import { SourcesPage } from "./pages/Sources";
import { ClassifyPage, needsAttention, type Decision } from "./pages/Classify";
import { ContractPage } from "./pages/Contract";
import { PipelinesPage } from "./pages/Pipelines";
import { OnboardPage } from "./pages/Onboard";
import { FilePicker } from "./pages/FilePicker";
import { BrandMark } from "./brand/BrandMark";
import { AutoIcon, InfoIcon, MoonIcon, SunIcon } from "./brand/Icons";
import { missingForSource } from "./pages/sourceReady";
import { chooseLocal } from "./pages/choose";
import { RemotePanel } from "./pages/Remote";
import { AboutPage } from "./pages/About";
import { HelpPage } from "./pages/Help";
import { CommandPalette } from "./CommandPalette";

/** The pipeline editor's address, overridable for a deployment that splits
 *  the two across hosts. */
const ETL_URL =
  (import.meta.env.VITE_ETL_URL as string | undefined) ?? "http://localhost:5173";

/** Four pages behind a rail, not a wizard.
 *
 * The work is not sequential. A schema gets read, a column is queried with the
 * business days later, a destination is agreed after that — and people come back
 * to a draft to change one thing. Numbered steps model the first pass and
 * obstruct every pass after it.
 *
 * Explanation lives in <details class="disclosure">, which is what the design
 * system provides for exactly this: there when someone wants to know why, folded
 * away when they already do. */
type Page = "pipelines" | "onboard" | "sources" | "classify" | "contract"
  | "remote" | "about" | "help";

const PAGES: { id: Page; label: string; icon: string }[] = [
  { id: "pipelines", label: "Pipelines", icon: "⎘" },
  { id: "onboard", label: "Onboard schema", icon: "⊞" },
  { id: "sources", label: "Sources", icon: "⛁" },
  { id: "classify", label: "Classify", icon: "◈" },
  { id: "contract", label: "Contract", icon: "◫" },
];

const PAGE_LABELS: Record<Page, string> = {
  pipelines: "Pipelines", onboard: "Onboard schema", sources: "Sources", classify: "Classify", contract: "Contract",
  remote: "Git remote", about: "About", help: "Help",
};
const PAGE_DETAILS: Record<Page, string> = {
  pipelines: "Find saved drafts and contract files",
  onboard: "Propose every table in a schema, confirm keys, deltas and classification", sources: "Configure inputs and discover schemas",
  classify: "Review column proposals and protection", contract: "Edit mappings, destinations and quality rules",
  remote: "Repository settings", about: "Product information and version", help: "Authoring reference and guidance",
};

const msg = (e: unknown) => (e instanceof Error ? e.message : String(e));

const HELP_KEY = "artio-help";

function systemTheme(): "light" | "dark" {
  try {
    return window.matchMedia?.("(prefers-color-scheme: dark)").matches === true
      ? "dark" : "light";
  } catch {
    return "light";
  }
}

/** What the reader has asked for, which is not the same as what is on screen.
 *  "system" means follow the OS and keep following it. */
type ThemeChoice = "system" | "light" | "dark";

/** One press moves one step. Ending back at system is the point: a two-state
 *  toggle has no way back to following the OS, so the first press strands you
 *  off it forever, and that is why the control was removed rather than fixed. */
const NEXT_CHOICE: Record<ThemeChoice, ThemeChoice> = {
  system: "light", light: "dark", dark: "system",
};

/** A new key, deliberately. The old "artio-theme" holds two-state values from
 *  a control that no longer exists, and reading it would resurrect a stale
 *  override of somebody's OS setting — the exact failure that got the toggle
 *  taken out. It is still never read and never written. */
const THEME_KEY = "artio.theme";

function storedChoice(): ThemeChoice {
  try {
    const saved = window.localStorage.getItem(THEME_KEY);
    return saved === "light" || saved === "dark" ? saved : "system";
  } catch {
    // Private browsing refuses the read. Following the OS is the right default
    // for somebody whose preference cannot be stored anyway.
    return "system";
  }
}

function themeLabel(choice: ThemeChoice, system: "light" | "dark"): string {
  const now = choice === "system"
    ? `Following the system (${system})` : `Theme: ${choice}`;
  const next = NEXT_CHOICE[choice];
  return `${now}. Switch to ${next === "system" ? "following the system" : next}.`;
}

export default function App() {
  const [page, setPage] = useState<Page>("pipelines");
  // Two facts, kept apart. What the OS says, which changes under us, and what
  // the reader asked for, which does not. Merging them is how a manual choice
  // used to get silently overwritten by the next system change.
  const [system, setSystem] = useState<"light" | "dark">(systemTheme);
  const [themeChoice, setThemeChoice] = useState<ThemeChoice>(storedChoice);
  const theme = themeChoice === "system" ? system : themeChoice;

  const [regions, setRegions] = useState<Region[]>([]);
  const [licence, setLicence] = useState<Licence | null>(null);
  const [selectedRegions, setSelectedRegions] = useState<string[]>(["CA"]);
  const [connections, setConnections] = useState<Connection[]>([]);
  const [connection, setConnection] = useState("");
  const [discovery, setDiscovery] = useState<Discovery | null>(null);
  const [result, setResult] = useState<ClassifyResult | null>(null);
  const [decisions, setDecisions] = useState<Record<string, Decision>>({});
  // Who signed for the columns the classifier found nothing in. Cleared
  // whenever a new classification arrives: the list it was a review of is
  // gone, so the signature against it is too.
  const [foldedReview, setFoldedReview] =
    useState<{ by: string; at: string; count: number } | null>(null);
  // Nameless at boot for the same reason a new one is: "new-contract" was a
  // name nobody chose, on the file the contract is committed under.
  const [draft, setDraft] = useState<Draft>(emptyDraft(""));
  const [rendered, setRendered] = useState<ContractResult | null>(null);
  const [busy, setBusy] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [healthy, setHealthy] = useState<boolean | null>(null);
  const nameRef = useRef<HTMLInputElement>(null);
  const [notices, setNotices] = useState<string[]>([]);
  const [browseFallback, setBrowseFallback] = useState(false);
  const [remote, setRemote] = useState<import("./api").Remote | null>(null);
  // Who the server says we are. Null until the first answer arrives, and
  // treated as an administrator until then — see canManage below.
  const [me, setMe] = useState<import("./api").Me | null>(null);
  const [publishing, setPublishing] = useState<"push" | "pr" | null>(null);
  const [published, setPublished] =
    useState<import("./api").Published | null>(null);
  const [kinds, setKinds] = useState<import("./api").SourceKind[]>([]);
  // The onboarding page owns its own flow; it hands the topbar its one action.
  const [onboardPrimary, setOnboardPrimary] =
    useState<{ label: string; run: () => void; off: boolean } | null>(null);
  const [kindsError, setKindsError] = useState<string | null>(null);
  const [drafts, setDrafts] = useState<Draft[]>([]);
  // Edits live in the draft until Save. Whether there are any is the
  // difference between switching pipelines freely and losing work.
  const [dirty, setDirty] = useState(false);
  const revision = useRef(0);
  const savePending = useRef(false);
  const [validating, setValidating] = useState(false);
  const [paletteOpen, setPaletteOpen] = useState(false);
  const [draftsLoading, setDraftsLoading] = useState(true);
  const [draftsError, setDraftsError] = useState<string | null>(null);
  const contentRef = useRef<HTMLDivElement>(null);
  const markDirty = useCallback(() => {
    revision.current += 1;
    setDirty(true);
    setJustSaved(false);
  }, []);

  // These routes preserve the same in-memory draft. Only replacing it, or
  // leaving the document, needs a discard warning.
  /** Whether to offer the controls that change this installation's settings.
   *
   * The server decides; this only decides what to draw. So the default when
   * we do not yet know — before /v1/auth/me answers, or if it fails — is to
   * show them. Hiding on an unknown answer would lock an administrator out of
   * their own settings over a transient error, with nothing on screen saying
   * why. Showing them costs, at worst, a 403 that says exactly what is wrong,
   * because every one of these routes is enforced server-side regardless of
   * what this code believes.
   */
  const canManage = me === null ? true : me.admin;

  function navigate(next: Page) {
    setPage(next);
    requestAnimationFrame(() => contentRef.current?.focus());
  }

  useEffect(() => {
    document.title = `${PAGE_LABELS[page]}${!listing && draft.name ? ` · ${draft.name}` : ""} · Artio Ingest`;
  }, [page, draft.name]);

  useEffect(() => {
    const guard = (e: BeforeUnloadEvent) => {
      if (!dirty && !savePending.current && !busy && !validating) return;
      e.preventDefault(); e.returnValue = "";
    };
    window.addEventListener("beforeunload", guard);
    return () => window.removeEventListener("beforeunload", guard);
  }, [dirty, busy, validating]);

  // Nothing is being authored on the list page, so the next step there is to
  // start something, not to write out what is not yet written.
  const listing = page !== "sources" && page !== "classify"
    && page !== "contract";

  useEffect(() => {
    document.documentElement.setAttribute("data-theme", theme);
  }, [theme]);

  // Following the system is the absence of a choice, so it is stored as the
  // absence of a key rather than as the word "system". A machine that has
  // never been told anything and one that has been told to go back to the OS
  // are the same machine, and should read the same on the next visit.
  useEffect(() => {
    try {
      if (themeChoice === "system") window.localStorage.removeItem(THEME_KEY);
      else window.localStorage.setItem(THEME_KEY, themeChoice);
    } catch {
      // Private browsing refuses the write. The choice still applies to this
      // session; it just will not outlive it.
    }
  }, [themeChoice]);

  // True while this App instance is on the page. Long-running waits (the
  // folder-chooser poll) consult it so a departed page stops asking.
  const mounted = useRef(true);
  useEffect(() => {
    mounted.current = true;
    return () => { mounted.current = false; };
  }, []);

  // Resample at subscription time so a change between render and mount is
  // not missed. Older browsers may expose only the legacy listener pair.
  useEffect(() => {
    let active = true;
    let remove: (() => void) | undefined;
    try {
      const mq = window.matchMedia?.("(prefers-color-scheme: dark)");
      const onChange = (e: { matches: boolean }) => {
        if (active) setSystem(e.matches === true ? "dark" : "light");
      };
      setSystem(mq?.matches === true ? "dark" : "light");
      if (typeof mq?.addEventListener === "function"
        && typeof mq.removeEventListener === "function") {
        remove = () => mq.removeEventListener("change", onChange);
        mq.addEventListener("change", onChange);
      } else if (typeof mq?.addListener === "function"
        && typeof mq.removeListener === "function") {
        remove = () => mq.removeListener(onChange);
        mq.addListener(onChange);
      }
    } catch {
      setSystem("light");
    }
    return () => {
      active = false;
      // Partial browser implementations must not break unmounting the app.
      try { remove?.(); } catch { /* Already inactive. */ }
    };
  }, []);

  const loadDrafts = () => {
    setDraftsLoading(true);
    setDraftsError(null);
    return api.drafts().then(setDrafts).catch((e) =>
      // Swallowing this used to render an empty list, which reads as "you have
      // no pipelines" — the one message that must never be a lie about someone
      // whose pipelines exist and whose API is merely down.
      setDraftsError(`Could not list drafts: ${msg(e)}`))
      .finally(() => setDraftsLoading(false));
  };

  /** Start a fresh pipeline.
   *
   * There was no way to do this. The draft was built once at mount and every
   * route back to a blank one went through retyping the contract name, which
   * silently re-points Save at a different file — so the way to get a new
   * pipeline was a gesture that looks exactly like renaming the open one. */
  /** Start one, and ask for its name by putting the cursor in it.
   *
   *  It used to name itself "untitled" and mean it: drafts accumulated under
   *  names nobody chose, and the name is the filename the contract is
   *  committed under. So a new pipeline starts nameless with the cursor in
   *  the title, and nothing else it can do will run until it is called
   *  something.
   */
  function newPipeline() {
    if (!leaveGuard()) return;
    setDirty(false);
    setDraft(emptyDraft(""));
    setTimeout(() => nameRef.current?.focus(), 0);
    setConnection("");
    setDiscovery(null);
    setResult(null); setFoldedReview(null);
    setRendered(null);
    setDecisions({});
    setError(null);
    setPage("sources");
  }

  /** Leave the open pipeline, asking first if it has unsaved edits.
   *
   * Opening another pipeline replaced the draft outright, so an alias typed and
   * not yet saved left with it and nothing said so. */
  function leaveGuard(): boolean {
    if (savePending.current || busy || validating || choosing || publishing) {
      setError("Wait for the current operation to finish before replacing this draft.");
      return false;
    }
    if (!dirty) return true;
    return confirm(
      `“${draft.name || "Unnamed pipeline"}” has unsaved changes.\n\nReplacing this draft loses them.`);
  }

  /** Open one that already exists on disk.
   *
   *  Starting one and opening one are the two ways in, so they sit together
   *  in the one place actions live rather than one at the top and one in the
   *  page heading below it.
   */
  async function openExisting() {
    setError(null);
    setNotices([]);
    const res = await chooseLocal("file", "Choose a contract to open",
                                 () => mounted.current);
    if (res.status === "unavailable") {
      setPage("pipelines");
      setBrowseFallback(true);
      return;
    }
    if (res.status === "abandoned") {
      setError("the file chooser was not answered; use Open existing again, "
        + "or browse from the Pipelines page");
      return;
    }
    if (res.status !== "done") return;
    try {
      const r = await api.importContract(res.path);
      loadDrafts();
      // The notes are about the file just read — what was inferred, what was
      // ignored — so they belong on the page it lands you on, not the one you
      // are leaving.
      setNotices(r.notes);
      if (leaveGuard()) openDraft(r.draft);
    } catch (e) { setError(msg(e)); }
  }

  function openDraft(d: Draft) {
    setDirty(false);
    setDraft(d);
    setConnection(d.connection ?? "");
    setDiscovery(null);
    setResult(null); setFoldedReview(null);
    setRendered(null);
    setDecisions({});
    setPage("contract");
  }

  const loadConnections = () =>
    api.connections().then(setConnections).catch((e) => setError(msg(e)));

  useEffect(() => {
    api.regions().then(setRegions).catch((e) => setError(msg(e)));
    // Whether the paid vault is available decides what the Classify screen may
    // offer. Read once: it is a property of the deployment, not of a draft.
    api.licence().then(setLicence).catch((e) => setError(msg(e)));
    api.health().then(() => setHealthy(true)).catch(() => setHealthy(false));
    api.remote().then(setRemote).catch(() => setRemote({ configured: false }));
    api.me().then(setMe).catch(() => setMe(null));
    api.sourceKinds().then(setKinds)
      .catch((e) => setKindsError(e instanceof Error ? e.message : String(e)));
    loadConnections();
    loadDrafts();
  }, []);

  /** What this job reads, in the shape the API takes.
   *
   * Built once and used by both discovery and classification: two callers each
   * assembling this from parts is how a screen ends up classifying one table
   * and reading the schema of another. */
  const jobSource = (): import("./api").JobSource => ({
    connection: connection || null,
    source_table: draft.source_table ?? null,
    source_query: draft.source_query ?? null,
    source_path: draft.source_path ?? null,
    source_format: draft.source_format ?? null,
    copybook: draft.copybook ?? null,
    code_page: draft.code_page ?? null,
    archive_to: draft.archive_to ?? null,
    encoding: draft.encoding ?? null,
    record_format: draft.record_format ?? null,
    // Without this, reading the schema of a positional file refuses a source
    // the form had fully described.
    layout: draft.layout ?? [],
  });

  const patchDraft = (patch: Partial<Draft>) => {
    markDirty();
    setDraft((d) => ({ ...d, ...patch }));
  };

  // The alias lives on the field itself, next to the name it renames, rather
  // than in a separate mapping block that could drift out of step with the
  // field list.
  const [mappingKey, setMappingKey] = useState(0);
  function setAddedColumns(next: import("./api").AddedColumn[]) {
    markDirty();
    setDraft((d) => ({ ...d, added_columns: next }));
  }

  function skipColumn(sourceName: string, skip: boolean) {
    markDirty();
    setDraft((d) => ({
      ...d,
      fields: (d.fields ?? []).map((f) =>
        f.name === sourceName ? { ...f, skip: skip || undefined } : f),
    }));
  }

  function renameColumn(sourceName: string, alias: string) {
    markDirty();
    setDraft((d) => ({
      ...d,
      fields: (d.fields ?? []).map((f) =>
        f.name === sourceName ? { ...f, target: alias || undefined } : f),
    }));
  }
  // The draft wins. Reading a schema copies the discovered fields into it
  // immediately, so the two agree at that moment — but only the draft carries
  // the edits made afterwards. Preferring the discovery meant that once you had
  // read a schema, every alias and every skip was written to a field list
  // nothing rendered from, and the boxes stayed empty however much you typed.
  const fields = draft.fields?.length ? draft.fields : (discovery?.fields ?? []);

  async function readSchema() {
    setBusy(true); setError(null);
    try {
      const d = await api.discover(jobSource());
      setDiscovery(d);
      patchDraft({ fields: d.fields, connection: connection || null });
      setResult(null); setRendered(null); setFoldedReview(null);
      // Reading the schema is what finishes Sources, and classifying it is the
      // reason to have read it. A failure stays put, because what needs fixing
      // is on this page.
      setPage("classify");
    } catch (e) {
      setError(msg(e)); setDiscovery(null);
    } finally { setBusy(false); }
  }

  async function classify() {
    setBusy(true); setError(null); setRendered(null);
    try {
      const r = await api.classify(selectedRegions, jobSource());
      setResult(r); setFoldedReview(null);
      // A decision already made stands, for every column the source still
      // has: a contract re-classified after its source changed must keep
      // what the reviewer declared — by hand or otherwise — and only take
      // proposals for columns that have none. Running the classifier again
      // is how a new column gets looked at, not how the old ones get
      // forgotten.
      const present = new Set((draft.fields ?? []).map((f) => f.name));
      const next: Record<string, Decision> = {};
      for (const [name, d] of Object.entries(decisions)) {
        if (present.has(name)) next[name] = d;
      }
      for (const p of r.columns) {
        // Class alone is enough. A column can be personal data with no
        // protection proposed — a person's name is the ordinary case — and
        // dropping those here is why the contract used to say nothing about
        // them at all. Presidio identified them; we discarded it.
        if (!p.class) continue;
        if (next[p.column]) continue;
        // Never pre-accepted. A screen that opens with everything ticked
        // collects a click, not a declaration.
        next[p.column] = {
          accepted: false,
          dataClass: p.class,
          // No proposed protection means exactly that: classified, in the
          // clear. Silence would default to protecting it, which is the safe
          // reading everywhere else but here would put encrypted names in a
          // warehouse nobody could then use.
          mode: p.mode ?? "none",
          tweakScope: p.mode === "fpe" ? "column" : "",
        };
      }
      setDecisions(next);
      markDirty();
    } catch (e) { setError(msg(e)); } finally { setBusy(false); }
  }

  const acceptedColumns = useMemo(
    () => Object.entries(decisions)
      .filter(([, d]) => d.accepted)
      .map(([name, d]) => ({
        name, class: d.dataClass, mode: d.mode,
        ...(d.mode === "fpe" || d.mode === "pseudonymize"
          ? { tweak_scope: d.tweakScope } : {}),
        ...(d.mode === "mask" && d.maskKeepLast
          ? { mask_keep_last: d.maskKeepLast } : {}),
        ...(d.mode === "encrypt"
          ? { subject_column: d.subjectColumn ?? "", subject_type: d.subjectType ?? "", determinism: "subject" } : {}),
        // Carried back out on every save. This rebuilds the whole block from
        // the decisions, so anything written server-side and not held here is
        // erased by the next save — and an acknowledgement that disappears
        // when someone presses Save is worse than none.
        ...(d.downgrade ?? {}),
        classified_by: result?.columns.find((c) => c.column === name)?.basis ?? undefined,
      })),
    [decisions, result],
  );

  /** Record that a PCI column protected by FPE is knowingly not descoped.
   *
   *  The draft is saved first because the endpoint amends a stored column, and
   *  the result is kept in the decision so the next save preserves it. */
  async function acknowledgeDowngrade(column: string, acknowledgedBy: string) {
    const saved = await saveDraft();
    if (!saved) throw new Error("could not save the draft before acknowledging");
    const res = await api.acknowledgeDowngrade(saved.name, column, acknowledgedBy);
    setDecisions((prev) => ({
      ...prev,
      [column]: { ...prev[column], downgrade: res.acknowledged },
    }));
  }

  async function saveDraft(extra: Partial<Draft> = {}) {
    if (savePending.current) return null;
    const named = (extra.name ?? draft.name).trim();
    if (!named) {
      setError("This pipeline needs a name first. It is the name it is saved "
        + "and committed under.");
      nameRef.current?.focus();
      return null;
    }
    savePending.current = true;
    const savingRevision = revision.current;
    setSaving(true); setError(null);
    try {
      const saved = await api.saveDraft({
        ...draft, ...extra,
        connection: connection || draft.connection,
        fields,
        ...(acceptedColumns.length
          ? { tokenization_columns: acceptedColumns as never[] }
          : {}),
      });
      loadDrafts();
      // The response is a snapshot, not permission to overwrite edits made
      // while the request was pending. Also stop validate/write on that path.
      if (revision.current !== savingRevision) {
        setError("An earlier snapshot was saved. Your newer edits are still unsaved; save again before validating.");
        return null;
      }
      setDraft(saved);
      setDirty(false);
      setJustSaved(true);
      setTimeout(() => setJustSaved(false), 2000);
      setMappingKey((k) => k + 1);
      return saved;
    } catch (e) { setError(msg(e)); return null; } finally {
      savePending.current = false;
      setSaving(false);
    }
  }

  const [contractDir, setContractDir] = useState<string>(
    () => window.localStorage.getItem("artio.contractDir") ?? "");
  const [wrote, setWrote] = useState<string | null>(null);
  // The button went back to reading "Save draft", which is what it said before
  // the click too.
  const [justSaved, setJustSaved] = useState(false);

  // The notes under the fields, which are 15% of the Contract page. They are
  // worth reading once and in the way, forever after. A warning is not a note
  // and is never hidden — the CSS says which is which.
  const [help, setHelp] = useState<boolean>(() => {
    try {
      return localStorage.getItem(HELP_KEY) === "on";
    } catch {
      return false;
    }
  });
  useEffect(() => {
    document.documentElement.setAttribute("data-help", help ? "on" : "off");
    try {
      localStorage.setItem(HELP_KEY, help ? "on" : "off");
    } catch {
      // Private browsing refuses the write; the setting still applies.
    }
  }, [help]);
  const [picking, setPicking] = useState(false);
  const [choosing, setChoosing] = useState(false);

  /** Validate, and save it when it validates.
   *
   *  These were two buttons and there was no second decision between them: the
   *  contract's home is a repository, and what the tool owes you is a valid
   *  file in a folder you picked once. An invalid one is not written — there is
   *  nothing to commit and the verdict says why.
   *
   *  The folder is asked for the first time and remembered after, so this is
   *  one click from the second contract onwards.
   */
  async function renderContract() {
    if (validating || savePending.current) return;
    setValidating(true);
    try { await validateAndWrite(); }
    finally { setValidating(false); }
  }

  async function validateAndWrite() {
    setWrote(null);
    setError(null);
    const saved = await saveDraft();
    if (!saved) return;

    let result;
    try {
      result = await api.renderContract(saved.name);
      setRendered(result);
    } catch (e) {
      setError(msg(e));
      return;
    }
    if (result.validation && result.validation.ok === false) return;

    const dir = contractDir || (await chooseContractDir());
    if (!dir) return;
    try {
      const r = await writeContract(dir);
      setContractDir(dir);
      window.localStorage.setItem("artio.contractDir", dir);
      setWrote(`${r.replaced ? "Replaced" : "Wrote"} ${r.path}`);
    } catch (e) {
      setError(msg(e));
    }
  }

  /** Send the contract to the repository, as a commit or a pull request.
   *
   *  Only offered once it has validated and been written: what lands in
   *  version control has already been refused if it was wrong, and a bad
   *  contract in a repository is one somebody else deploys.
   */
  async function publish(mode: "push" | "pr") {
    setError(null);
    setPublished(null);
    setPublishing(mode);
    try {
      setPublished(await api.publish(draft.name, {
        mode,
        message: `Contract ${draft.name}`,
      }));
    } catch (e) {
      setError(msg(e));
    } finally {
      setPublishing(null);
    }
  }

  /** The system folder chooser, or the in-app one where there is no desktop. */
  async function chooseContractDir(): Promise<string | null> {
    setChoosing(true);
    const res = await chooseLocal("folder", "Choose where contracts are written",
                                 () => mounted.current);
    setChoosing(false);
    if (res.status === "unavailable") setPicking(true);
    if (res.status === "abandoned") {
      setError("the folder chooser was not answered; use the in-app browser");
      setPicking(true);
    }
    return res.status === "done" ? res.path : null;
  }

  /** Write the contract to a file — the artifact artio-run executes.
   *
   *  Saves first, for the same reason renderContract does: the endpoint works
   *  from the stored draft, so writing without saving would put the previously
   *  stored version on disk while the screen showed something else. A new draft
   *  has no stored version at all, which is why this used to fail with "no
   *  draft 'new-contract'". */
  async function writeContract(path: string) {
    const saved = await saveDraft();
    if (!saved) throw new Error("could not save the draft before writing it");
    return api.writeContract(saved.name, path);
  }

  /** The one thing this page is for, in the one place an action lives.
   *
   *  Each page used to carry its own button in its own header, so the primary
   *  action moved as you walked through the product and the topbar showed the
   *  same two saves whatever you were doing. The topbar carries it now: start
   *  one, read it, classify it, save it.
   */
  const sourceMissing = missingForSource(draft, connection, kinds);
  const sourceLabelForRun = draft.source_path || draft.source_table
    || (draft.source_query ? "a query" : "") || draft.copybook
    || ((draft.layout ?? []).length ? "a positional layout" : "")
    || (connection ? connection : "");
  // The columns the classify page folds away, counted here because the
  // contract step is where refusing to save actually costs something. A
  // signature is against a count: if reclassifying changes what is folded,
  // the old one no longer answers for this list.
  const foldedCount = (result?.columns ?? []).filter(
    (p) => !needsAttention(p, decisions[p.column], licence?.licensed ?? false)).length;
  const foldedUnreviewed = foldedCount > 0
    && (!foldedReview || foldedReview.count !== foldedCount);

  /** Applying one column's decision.
   *
   *  Out of the JSX because twenty lines of policy inside an attribute is
   *  where the two rules below stopped being readable, not for any
   *  performance reason — that was measured and there was none.
   */
  const decide = useCallback((col: string, patch: Partial<Decision>) => {
    markDirty();
    setDecisions((d) => {
      const next = { ...d[col], ...patch };
      // Without a licensed vault, PCI cannot mean vault-token. Say what will
      // happen rather than letting someone choose a mode the contract will be
      // refused for.
      if (next.dataClass === "pci" && !(licence?.licensed ?? false)
          && next.mode === "vault-token") {
        next.mode = "fpe";
        next.tweakScope = next.tweakScope || "column";
      }
      // A changed class or mode invalidates an acknowledgement that was given
      // about the previous pair.
      if (patch.dataClass !== undefined || patch.mode !== undefined) {
        if (!(next.dataClass === "pci" && next.mode === "fpe")) {
          delete next.downgrade;
        }
      }
      return { ...d, [col]: next };
    });
  }, [licence, markDirty]);

  /** Accepting a named set of columns in one act.
   *
   *  Which columns is decided on the Classify page and is deliberately narrow
   *  — see isUncontested. All this does is tick the box: no class, mode or
   *  tweak scope is touched, so what gets accepted is exactly what was on the
   *  screen when the button was pressed. Columns outside the list are left
   *  alone, which is what makes "PCI is never in this set" a mechanism rather
   *  than a sentence in a tooltip.
   */
  const acceptMany = useCallback((cols: string[]) => {
    if (!cols.length) return;
    markDirty();
    setDecisions((d) => {
      const next = { ...d };
      for (const col of cols) {
        // A column with no decision has nothing to accept. Inventing one here
        // would accept a classification nobody ever proposed.
        if (!next[col]) continue;
        next[col] = { ...next[col], accepted: true };
      }
      return next;
    });
  }, [markDirty]);

  /** The way back. A bulk action nobody can undo in one press is one people
   *  are right to be afraid of, so this unticks everything and keeps every
   *  class and mode intact. */
  const clearAcceptances = useCallback(() => {
    markDirty();
    setDecisions((d) => Object.fromEntries(
      Object.entries(d).map(([col, v]) => [col, { ...v, accepted: false }])));
  }, [markDirty]);

  const reviewFolded = useCallback((by: string, count: number) =>
    setFoldedReview({ by, at: new Date().toISOString(), count }), []);


  const primary: { label: string; run: () => void; off: boolean; why: string } =
    page === "onboard"
      ? (onboardPrimary ? { ...onboardPrimary, why: "" }
        : { label: "Propose tables", run: () => {}, off: true, why: "" })
    : page === "sources"
      ? { label: busy ? "Reading…" : "Read schema", run: readSchema, off: busy,
          why: sourceMissing
            ? `This needs ${sourceMissing} before its schema can be read.`
            : "" }
      : page === "classify"
        ? { label: busy ? "Classifying…" : "Run classification", run: classify,
            off: busy,
            why: sourceLabelForRun
              ? ""
              : "There is nothing to classify yet. Choose what this pipeline "
                + "reads on the Source page, then read its schema." }
        : page === "contract"
          ? { label: saving ? "Saving…" : choosing ? "Choosing…" : "Validate and save",
              run: renderContract, off: saving || choosing || validating,
              why: foldedUnreviewed
                ? `${foldedCount} columns are folded away on the Classify page `
                  + "and nobody has signed for them. The classifier finding "
                  + "nothing in a column is not the same as there being nothing "
                  + "in it. Open them, read them, and put a name to it."
                : "" }
          : { label: "New pipeline", run: newPipeline, off: false, why: "" };

  /** Press it and find out.
   *
   *  A greyed button is a dead end: it will not act and it will not say why,
   *  and the reason was reduced to a tooltip nobody hovers. So the button
   *  stays live, and a press it cannot honour answers with what is missing —
   *  in the same place every other refusal in this product appears.
   */
  function runPrimary() {
    if (!listing && !draft.name.trim()) {
      setError("This pipeline needs a name first. It is the name it is saved "
        + "and committed under.");
      nameRef.current?.focus();
      return;
    }
    if (primary.why) {
      setError(primary.why);
      return;
    }
    setError(null);
    primary.run();
  }

  useEffect(() => {
    const shortcuts = (e: KeyboardEvent) => {
      if (!(e.metaKey || e.ctrlKey) || e.altKey) return;
      const key = e.key.toLowerCase();
      if (key === "k") {
        e.preventDefault();
        if (!e.repeat) setPaletteOpen((open) => !open);
      }
      if (key === "s") {
        e.preventDefault();
        if (!e.repeat && !listing && !paletteOpen && !savePending.current
          && !busy && !validating && !choosing && !publishing) void saveDraft();
      }
    };
    window.addEventListener("keydown", shortcuts);
    return () => window.removeEventListener("keydown", shortcuts);
  });

  return (
    <div className="app-shell">
      <a className="skip-link" href="#main-content" onClick={() => contentRef.current?.focus()}>Skip to main content</a>
      <aside className="rail">
        {/* Not a link. It went nowhere and did nothing, and being an anchor it
            still took the first press of Tab on every screen — a keyboard user
            paid a stop for the logo before reaching anything they could use. */}
        <div className="brand">
          {/* The mark and the name. What it is belongs in About, not under
              the logo on every screen. */}
          <span className="brand-mark"><BrandMark height={46} /></span>
          <span><strong>Artio Ingest</strong></span>
        </div>
        {/* API status, the theme control and the field-notes control are
          separate from workspace navigation. */}
        <div className="rail-status">
          <span className="health">
            <i style={{ background: healthy === null ? "var(--text-tertiary)" : healthy ? "var(--success)" : "var(--error)" }} />
            {healthy === null ? "checking API" : healthy === false ? "api unreachable" : "api ready"}
          </span>
          <div className="rail-settings">
            <button
              type="button"
              className="icon-toggle theme-choice"
              data-choice={themeChoice}
              aria-label={themeLabel(themeChoice, system)}
              title={themeLabel(themeChoice, system)}
              onClick={() => setThemeChoice(NEXT_CHOICE[themeChoice])}
            >
              {themeChoice === "system" ? <AutoIcon />
                : themeChoice === "dark" ? <MoonIcon /> : <SunIcon />}
            </button>
            <button
              className="icon-toggle"
              role="switch"
              aria-checked={help}
              aria-label="Field notes"
              title={help ? "Hide field notes" : "Show field notes"}
              onClick={() => setHelp((h) => !h)}
            >
              <InfoIcon />
            </button>
          </div>
        </div>

        <nav aria-label="Workspace navigation">
          <span className="nav-group-label">Workspace</span>
          {PAGES.map((p) => (
            <button
              key={p.id}
              className={`nav-item${page === p.id ? " active" : ""}`}
              aria-current={page === p.id ? "page" : undefined}
              title={p.label}
              onClick={() => navigate(p.id)}
            >
              <span aria-hidden="true">{p.icon}</span>
              {p.label}
            </button>
          ))}
          {/* Publishing is where a contract goes after it is written, so it
              belongs after the page that writes it — not buried under the
              status line where nobody found it. */}
          <span className="nav-group-label">Manage & connect</span>
          <button
            className={`nav-item after-rule${page === "remote" ? " active" : ""}`}
            aria-current={page === "remote" ? "page" : undefined}
            onClick={() => navigate("remote")}
          >
            <span aria-hidden="true">⇧</span>
            {remote?.configured ? remote.repo : "Git remote"}
            {remote?.configured && remote.credential === "env-missing" && (
              <small className="status-text warning">no token</small>
            )}
          </button>
          {/* The other half of the estate. A contract authored here is what
              those pipelines read, so the pair belongs one click apart
              rather than one port number apart. */}
          <a className="nav-item tool-switch" href={ETL_URL}>
            <span aria-hidden="true">◫</span>
            Artio ETL
          </a>
        </nav>

        <div className="rail-footer">
          {/* Reading material is somewhere you go, not something that opens
              on top of what you were doing. */}
          <button
            className="link-button"
            style={{ textAlign: "left", padding: 0 }}
            aria-current={page === "help" ? "page" : undefined}
            onClick={() => navigate("help")}
          >
            Help
          </button>
          <button
            className="link-button"
            style={{ textAlign: "left", padding: 0 }}
            aria-current={page === "about" ? "page" : undefined}
            onClick={() => navigate("about")}
          >
            About
          </button>
        </div>
      </aside>

      <main>
        <div className="topbar">
          <div className="topbar-title">
            <div className="workspace-crumb" aria-label="Breadcrumb">
              <span>Workspace</span><span aria-hidden="true">/</span><span>{PAGE_LABELS[page]}</span>
            </div>
            {listing && <h1>{PAGE_LABELS[page]}</h1>}
            {/* The name is the title, and the title is where you rename it.
                The line above it said "Draft · Sources", which repeated the
                page the nav already has highlighted and labelled every
                pipeline in the product identically. The list page is not
                authoring anything, so it holds no name at all. */}
            {!listing && (
              <input
                ref={nameRef}
                className="title-field"
                aria-label="Pipeline name"
                placeholder="name this pipeline"
                value={draft.name}
                onChange={(e) => patchDraft({ name: e.target.value })}
              />
            )}
            {!listing && <span className={`draft-state${dirty ? " is-dirty" : ""}`} role="status">
              {saving ? "Saving snapshot…" : dirty ? "Unsaved changes" : justSaved ? "Progress saved" : "Draft workspace"}
              <span> · pages keep your edits</span>
            </span>}
          </div>
          <div className="topbar-actions">
            <button className="secondary-button search-trigger" aria-label="Search pages (Cmd or Ctrl K)"
              aria-haspopup="dialog" onClick={() => setPaletteOpen(true)}>
              <span aria-hidden="true">⌕</span> Search <kbd>⌘ / Ctrl K</kbd>
            </button>
            {/* Just the button. It is only grey while it is working. */}
            <button
              className="primary-button"
              onClick={runPrimary}
              disabled={primary.off}
            >
              {primary.label}
            </button>
            {listing && (
              <button className="secondary-button" onClick={openExisting}>
                Open existing…
              </button>
            )}
            {/* Nothing is open on the list page, so there is no progress to
                save there — it would have asked to name a pipeline you are
                not looking at. */}
            {!listing && (
              <button className="secondary-button" onClick={() => saveDraft()}
                      disabled={saving || busy || validating || choosing || !!publishing}>
                {saving ? "Saving…" : justSaved ? "Saved" : "Save progress"}
              </button>
            )}
          </div>
        </div>

        <div className="content" id="main-content" ref={contentRef} tabIndex={-1} aria-label={PAGE_LABELS[page]}>
          {!listing && <h1 className="sr-only">{PAGE_LABELS[page]} · {draft.name || "Unnamed pipeline"}</h1>}
          {error && <p className="form-error" role="alert" style={{ marginTop: 0 }}>{error}</p>}
          {notices.map((n) => (
            <p className="inline-notice" style={{ margin: 0 }} key={n}>{n}</p>
          ))}
          {picking && (
            <div className="authoring-panel" style={{ marginBottom: 18 }}>
              <header>
                <div>
                  <span className="eyebrow">Save contract</span>
                  <h3>Choose a folder for {draft.name}.yaml</h3>
                  <p>
                    The system folder chooser is unavailable here, so browse to
                    the folder and save into it.
                  </p>
                </div>
                <button className="secondary-button" onClick={() => setPicking(false)}>
                  Cancel
                </button>
              </header>
              <FilePicker
                busy={saving}
                onPick={() => {}}
                pickDirLabel="Save here"
                onPickDir={async (dir) => {
                  try {
                    const r = await writeContract(dir);
                    setContractDir(dir);
                    window.localStorage.setItem("artio.contractDir", dir);
                    setError(null);
                    setPicking(false);
                    setWrote(`${r.replaced ? "Replaced" : "Wrote"} ${r.path}`);
                  } catch (e) {
                    setError(msg(e));
                  }
                }}
              />
              {contractDir && (
                <p className="inline-notice" style={{ marginBottom: 0 }}>
                  Last saved to {contractDir} —{" "}
                  <button
                    className="link-button"
                    onClick={async () => {
                      try {
                        const r = await writeContract(contractDir);
                        setError(null);
                        setPicking(false);
                        setWrote(`${r.replaced ? "Replaced" : "Wrote"} ${r.path}`);
                      } catch (e) { setError(msg(e)); }
                    }}
                  >
                    save there again
                  </button>
                </p>
              )}
            </div>
          )}
          {published && (
            <p className="inline-notice" style={{ marginTop: 0 }}>
              {published.mode === "pr" ? "Opened on" : "Committed to"}{" "}
              <strong>{published.branch}</strong> in {published.repo} as{" "}
              {published.path}.{" "}
              {published.pull_request && (
                <a href={published.pull_request} target="_blank"
                   rel="noreferrer">Open the pull request</a>
              )}
              {published.mode === "pr" && !published.pull_request
                && "The commit landed; the pull request link could not be read."}
              {" "}
              <button className="link-button" onClick={() => setPublished(null)}>
                dismiss
              </button>
            </p>
          )}
          {wrote && (
            <p className="inline-notice" style={{ marginTop: 0 }}>
              {wrote} — this is the file artio-run executes.{" "}
              {remote?.configured ? (
                <>
                  <button className="link-button" disabled={!!publishing}
                          onClick={() => publish("pr")}>
                    {publishing === "pr" ? "Opening…" : "Open a pull request"}
                  </button>{" · "}
                  <button className="link-button" disabled={!!publishing}
                          onClick={() => publish("push")}>
                    {publishing === "push"
                      ? "Pushing…" : `Push to ${remote.branch}`}
                  </button>{" · "}
                </>
              ) : (
                <>
                  <button className="link-button"
                          onClick={() => setPage("remote")}>
                    Publish it to git
                  </button>{" · "}
                </>
              )}
              <button className="link-button" onClick={() => setWrote(null)}>dismiss</button>
            </p>
          )}

          {page === "remote" && (
            <div className="page-stack">
              <RemotePanel remote={remote} onSaved={setRemote} canManage={canManage} />
            </div>
          )}
          {page === "about" && <AboutPage version={__APP_VERSION__} />}
          {page === "help" && <HelpPage />}

          {page === "onboard" && (
            <OnboardPage
              connections={connections}
              kinds={kinds}
              regions={regions}
              onGenerated={loadDrafts}
              onPrimary={setOnboardPrimary}
            />
          )}
          {page === "pipelines" && (
            <PipelinesPage
              drafts={drafts}
              loading={draftsLoading}
              loadError={draftsError}
              current={draft.name}
              onOpen={(d) => { if (leaveGuard()) openDraft(d); }}
              onDelete={async (name) => {
                await api.deleteDraft(name);
                loadDrafts();
              }}
              onImported={(d, notes) => {
                setNotices(notes);
                if (leaveGuard()) openDraft(d);
              }}
              fallback={browseFallback}
              onFallbackShown={() => setBrowseFallback(false)}
              onRefresh={loadDrafts}
              onNew={newPipeline}
            />
          )}

          {page === "sources" && (
            <SourcesPage
              connections={connections}
              selected={connection}
              onSelect={(n) => {
                markDirty();
                setConnection(n); setDiscovery(null); setResult(null); setRendered(null);
                setFoldedReview(null);
              }}
              onCreated={loadConnections}
              canManage={canManage}
              discovery={discovery}
              onDiscover={readSchema}
              busy={busy}
              draft={draft}
              onSourceChange={patchDraft}
              kinds={kinds}
              kindsError={kindsError}
            />
          )}

          {page === "classify" && (
            <ClassifyPage
              regions={regions}
              selectedRegions={selectedRegions}
              onToggleRegion={(code) => {
                if (code === "GLOBAL") return;
                setSelectedRegions((s) =>
                  s.includes(code) ? s.filter((c) => c !== code) : [...s, code]);
                setResult(null); setFoldedReview(null);
              }}
              connection={connection}
              // The copybook counts as naming the source. Without it a
              // copybook-only pipeline arrived here told to go and choose what
              // it reads, having just done exactly that, with the run button
              // disabled behind the message.
              sourceLabel={draft.source_path
                || draft.source_table
                || (draft.source_query ? "a query" : "")
                || draft.copybook
                || ((draft.layout ?? []).length ? "a positional layout" : "")
                || (connection ? `${connection}` : "")}
              result={result}
              decisions={decisions}
              foldedReview={foldedReview}
              onReviewFolded={reviewFolded}
              licence={licence}
              onAcknowledge={acknowledgeDowngrade}
              onDecide={decide}
              onAcceptMany={acceptMany}
              onClearAcceptances={clearAcceptances}
              onRun={classify}
              busy={busy}
            />
          )}

          {page === "contract" && (
            <ContractPage
              draft={draft}
              fields={fields}
              proposals={result?.columns ?? []}
              accepted={acceptedColumns}
              onChange={patchDraft}
              onRender={renderContract}
              onWrite={writeContract}
              onRename={renameColumn}
              onSkip={skipColumn}
              onAddedChange={setAddedColumns}
              mappingKey={mappingKey}
              rendered={rendered}
              saving={saving}
              saved={drafts.some((d) => d.name === draft.name)}
            />
          )}
        </div>
      </main>
      <CommandPalette open={paletteOpen} onClose={() => setPaletteOpen(false)}
        commands={(Object.keys(PAGE_LABELS) as Page[]).map((id) => ({
          id, label: PAGE_LABELS[id], detail: PAGE_DETAILS[id], run: () => navigate(id),
        }))} />
    </div>
  );
}
