export type Region = {
  code: string;
  name: string;
  entities: string[];
  actionable_entities: string[];
  recognizer_count: number;
};

export type Connection = {
  name: string;
  kind: string;
  environment: string;
  table?: string;
  query?: string;
  path?: string;
  copybook?: string;
  code_page?: string;
  dsn?: string;
  dsn_env?: string;
  /** A credential by reference in any scheme the run resolves — vault:<mount>/data/<path>#<key>,
   *  awssm:<name>#<key>, azkv:<vault>/<secret>, file:<path>; dsn_env is the env: shorthand. */
  dsn_ref?: string;
  /** Bootstrap brokers for a stream. An address, not a credential. */
  brokers?: string;
  /** A connector's own settings (host, user, schema, tls ...). Never a credential. */
  options?: Record<string, string>;
  credential?: "resolved" | "env-missing" | "runtime" | "missing" | "not-required";
};

// target is the destination column name when the contract renames it; absent
// means the column keeps its source name.
export type Field = { name: string; type: string; nullable: boolean; target?: string; skip?: boolean };

export type Discovery = {
  connection: string;
  decoder: string;
  columns: string[];
  fields: Field[];
  added_columns: AddedColumn[];
  row_count: number;
  warnings: string[];
};

export type Draft = {
  name: string;
  connection: string | null;
  flow: string;
  fields: Field[];
  added_columns: AddedColumn[];
  tokenization_columns: Record<string, unknown>[];
  vault: string;
  requires_seed: boolean;
  luhn_scan: string | null;
  dest_format: string;
  dest_table: string | null;
  catalog_provider: string;
  catalog_uri: string | null;
  catalog_props_ref: string | null;
  /** The catalog this job writes through, by name. Its address lives
   *  on the catalog, not repeated on every pipeline. */
  catalog?: string | null;
  /** Whether the run may create the destination table. */
  create_if_absent?: boolean;
  /** What this job reads. The connection supplies the credential and the
   *  engine; the table or the file belongs to the pipeline. */
  source_table?: string | null;
  source_query?: string | null;
  source_path?: string | null;
  source_format?: string | null;
  copybook?: string | null;
  code_page?: string | null;
  encoding?: string | null;
  /** For a file source: where the file goes once a run has ingested it.
   *  Part of the contract, so the landing directory empties as runs succeed. */
  archive_to?: string | null;
  load_mode: string;
  /** snapshot: the column the table is partitioned by; the run replaces
   *  its own value's partition. Usually the added business_date. */
  partition_by?: string | null;
  /** Where append lands files before they are committed. Required for
   *  append, unused by upsert. */
  landed_prefix?: string | null;
  /** Further locations every shard is written to, in the same pass. */
  mirrors?: string[];
  /** Further catalogs the same load is committed into, each over one of the
   *  mirrors: a mirror is a copy; this makes the copy a table there too. */
  catalogs_also?: { catalog: string; mirror: string }[];
  /** Locations that differ per environment. The authored paths are the
   *  default for every environment; this states only what differs. */
  env_paths?: Record<string, Record<string, string>>;
  load_keys: string[];
  watermark_column: string | null;
  partition_column: string | null;
  parallel: number;
  /** Roll the output at about this many bytes; 0 means the 128MB default. */
  shard_bytes?: number;
  description?: string | null;
  schema_evolution?: string;
  layout?: { name: string; start: number; end: number }[];
  source_no_header?: boolean;
  source_delimiter?: string | null;
  ascii_charset?: string | null;
  /** fixed | rdw | bdw. Independent of encoding. */
  record_format?: string | null;
  split_strategy?: string | null;
  tokenize_workers?: number;
  vault_concurrency?: number;
  /** Record ranges decoded at once; 0 or 1 reads on a single core. */
  decode_workers?: number;
  /** Records per batch; 0 means 8192. Every decode worker holds one. */
  batch_rows?: number;
  /** Values in one tokenize request; 0 means 10000. One request, one txn. */
  vault_window?: number;
  transfer_provider: string | null;
  transfer_bucket: string | null;
  transfer_dest_path: string | null;
  transfer_auth_ref: string | null;
  policy_schema_check: string;
  policy_on_drift: string;
  dq_rules: Record<string, unknown>[];
  accepted_by: string | null;
  updated_at?: string | null;
};

export type DQProblem = { index: number; check: string; problem: string };
export type DQSuggestion = { rule: Record<string, unknown>; why: string };

/** Where contracts are published. The token is not here because it is not
 *  held anywhere — token_env names an environment variable the API reads at
 *  the moment it publishes, and `credential` reports whether it is set. */
export type Remote = {
  configured: boolean;
  provider?: "github" | "bitbucket";
  repo?: string;
  branch?: string;
  directory?: string;
  token_env?: string;
  token_file?: string;
  username?: string;
  api_base?: string;
  credential?: "resolved" | "env-missing";
  credential_note?: string;
};

export type Published = {
  name: string;
  repo: string;
  provider: string;
  path: string;
  branch: string;
  mode: "push" | "pr";
  url: string;
  commit: string;
  replaced: boolean | null;
  pull_request?: string;
};

export type DiscoveredContract = {
  path: string;
  name: string;
  flow: string | null;
  source_kind: string | null;
  table: string | null;
  tokenized_columns: number;
};

export type BrowseListing = {
  path: string;
  parent: string | null;
  roots: string[];
  dirs: { name: string; path: string }[];
  files: {
    name: string;
    path: string;
    size: number;
    contract: {
      name: string; flow: string | null; source_kind: string | null;
      table: string | null; tokenized_columns: number;
    } | null;
  }[];
  truncated: boolean;
};

export type AddedColumn = { name: string; type: string; value: string };

/** What a job reads. A database source names a connection for its credential
 *  and a table of its own; a file source names only a path. */
export type JobSource = {
  connection?: string | null;
  source_table?: string | null;
  source_query?: string | null;
  source_path?: string | null;
  source_format?: string | null;
  copybook?: string | null;
  code_page?: string | null;
  archive_to?: string | null;
  encoding?: string | null;
  record_format?: string | null;
  layout?: { name: string; start: number; end: number }[];
};

/** Served by the API rather than held here. The UI kept its own list of six,
 *  so five engines and three file formats the platform supports could be run
 *  by it and not chosen in it. */
export type SourceKind = {
  kind: string;
  category: "database" | "file" | "stream";
  source_kind: string;
  connection_fields: string[];
  job_fields: string[];
  needs_connection: boolean;
  /** Read through a connector compiled into the engine (artio-connect). */
  connector?: boolean;
  describe?: string;
  listable?: boolean;
};

export type CatalogRef = {
  name: string;
  provider: string;
  uri: string;
  props_ref: string | null;
  landed_prefix: string | null;
  environment: string;
  credential: string;
};

export type CatalogBrowse = {
  ok: boolean;
  detail: string | null;
  namespaces: string[];
  tables: string[];
  columns: { name: string; type: string; required: boolean }[];
  exists: boolean | null;
};

export type TableRef = {
  schema: string; name: string; kind: string; qualified: string;
};

export type MappedColumn = {
  skip: boolean;
  generated: boolean;
  value: string | null;
  source_name: string | null;
  source_type: string | null;
  source_descriptor: string | null;
  nullable: boolean | null;
  alias: string | null;
  target_name: string;
  target_type: string | null;
  target_type_source: string | null;
  in_table: boolean;
  data_class: string | null;
  mode: string | null;
  tweak_scope: string | null;
  classified_by: string | null;
  effect: string | null;
};

export type ColumnMapping = {
  columns: MappedColumn[];
  table_exists: boolean;
  /** Why the destination could not be read, when it could not be asked at all —
   *  distinct from a table that simply does not exist yet, which is normal. */
  catalog_error: string | null;
  unmatched_table_columns: { name: string; type: string; required: boolean }[];
  tokenized: number;
  renamed: number;
  skipped: number;
  added: number;
  classified: number;
  unprotected: number;
};

export type ContractResult = {
  name: string;
  yaml: string;
  contract: unknown;
  validation: { validator: string; ok: boolean | null; detail: string };
  warnings: string[];
};

/** Whether `vault-token` can be offered at all (§8.1). */
export type Licence = {
  licensed: boolean;
  vault_configured: boolean;
  vault_uri: string | null;
  detail: string;
  vault_uri_env: string;
  licence_env: string;
};

/** The record §4.4 requires on a PCI column protected by FPE instead. */
export type Downgrade = {
  downgraded_from: string;
  downgrade_reason: string;
  descoping: string;
  acknowledged_by: string;
  acknowledged_at: string;
};

export const emptyDraft = (name: string): Draft => ({
  name, connection: null, flow: "direct-ingest", fields: [], added_columns: [],
  tokenization_columns: [], vault: "vault-prod", requires_seed: false,
  // luhn_scan is deliberately not defaulted here or offered as a control:
  // the engine does not yet perform the scan, and a contract that names a
  // control nothing runs asserts more protection than exists. The field
  // stays on the draft for forward compatibility.
  luhn_scan: null, dest_format: "iceberg", dest_table: null,
  catalog_provider: "rest", catalog_uri: null, catalog_props_ref: null,
  catalog: null, create_if_absent: false,
  source_table: null, source_query: null, source_path: null,
  source_format: null, copybook: null, code_page: null, archive_to: null, encoding: null,
  load_mode: "append", partition_by: null, load_keys: [], watermark_column: null,
  landed_prefix: null,
  partition_column: null, parallel: 0, shard_bytes: 0, description: null, schema_evolution: "none",
  mirrors: [], catalogs_also: [], env_paths: {}, layout: [], source_no_header: false, source_delimiter: null, record_format: null, tokenize_workers: 0, vault_concurrency: 0,
  decode_workers: 0, batch_rows: 0, vault_window: 0, transfer_provider: null,
  transfer_bucket: null, transfer_dest_path: null, transfer_auth_ref: null,
  policy_schema_check: "fingerprint", policy_on_drift: "fail", dq_rules: [],
  accepted_by: null,
});

export type Agreement = "agree" | "disagree" | "values-only" | "names-only" | "none";

export type Proposal = {
  column: string;
  entity: string | null;
  class: string | null;
  mode: string | null;
  basis: string;
  hit_rate: number;
  mean_score: number;
  name_entities: string[];
  agreement: Agreement;
  free_text: boolean;
  note: string;
};

export type ClassifyResult = {
  review_required: string;
  regions_used: string[];
  recognizers_registered: number;
  rows_sampled: number;
  decoder: string;
  warnings: string[];
  columns: Proposal[];
};

/** The readable part of a refusal.
 *
 * detail is not always a string. The write endpoint answers with the reason
 * nested inside a validation result, and passing that object to Error() put
 * "[object Object]" on screen in place of a message that named the column, the
 * class it was given and what was missing. */
function readable(d: unknown): string {
  if (typeof d === "string") return d;
  if (d && typeof d === "object") {
    const o = d as Record<string, unknown>;
    const head = typeof o.error === "string" ? o.error : "";
    const nested = o.validation && typeof o.validation === "object"
      ? (o.validation as Record<string, unknown>).detail
      : undefined;
    const tail = typeof nested === "string" ? nested : "";
    // A refusal that lists what is wrong is throwing the list away without
    // this: "the remote is not usable" told nobody which field to fix.
    const problems = Array.isArray(o.problems)
      ? o.problems.filter((x): x is string => typeof x === "string").join("; ")
      : "";
    if (head || tail || problems)
      return [head, tail, problems].filter(Boolean).join(" — ");
    if (Array.isArray(o)) return o.map(readable).join("; ");
    try {
      return JSON.stringify(d);
    } catch {
      /* fall through */
    }
  }
  return String(d);
}

async function json<T>(res: Response): Promise<T> {
  if (!res.ok) {
    let detail = await res.text();
    try {
      const parsed = JSON.parse(detail);
      detail = readable(parsed.detail ?? parsed);
    } catch {
      /* plain text body */
    }
    // SSO: a 401 that says it came from the oidc gate is not an error to
    // show — it is a redirect instruction. Bounce to sign-in, carrying the
    // current screen so the callback lands back here. Basic mode needs no
    // shim: the browser prompts natively on the WWW-Authenticate header.
    if (res.status === 401 && res.headers.get("X-ARTIO-AUTH") === "oidc") {
      const here = window.location.pathname + window.location.search + window.location.hash;
      if (!window.location.pathname.startsWith("/v1/auth/")) {
        window.location.assign(`/v1/auth/login?next=${encodeURIComponent(here)}`);
        return new Promise<T>(() => {}); // navigation owns the page now
      }
    }
    // The status travels with the message. Callers that want to tell "this
    // failed" from "this does not exist yet" cannot do it from prose, and the
    // difference decides whether a red banner is shown to someone who has done
    // nothing wrong.
    const err = new Error(detail) as Error & { status?: number };
    err.status = res.status;
    throw err;
  }
  return res.json() as Promise<T>;
}

/** For DELETE, which answers 204 with no body.
 *
 * fetch only rejects on a network failure, so a refused delete resolved like a
 * successful one: the row stayed, the list refreshed, and nothing was said. */
async function noContent(res: Response): Promise<void> {
  if (!res.ok) {
    let detail = await res.text();
    try {
      detail = JSON.parse(detail).detail ?? detail;
    } catch {
      /* plain text body */
    }
    const err = new Error(detail || `${res.status} ${res.statusText}`) as Error
      & { status?: number };
    err.status = res.status;
    throw err;
  }
}

const post = (url: string, body: unknown) =>
  fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });

/** Who the server says you are, and what it will let you change.
 *
 * The server enforces this regardless of what any client believes — an author
 * who called createConnection anyway gets a 403 with a readable message. What
 * this is for is not offering a control that is going to refuse: a disabled
 * button with a reason beside it is a better answer than a form that fails on
 * submit.
 */
export type Me = {
  user: string;
  admin: boolean;
  auth_mode: "none" | "basic" | "oidc";
  admin_group_configured: boolean;
};

export const api = {
  health: () => fetch("/v1/health").then(json<{ status: string }>),

  me: () => fetch("/v1/auth/me").then(json<Me>),

  regions: () => fetch("/v1/regions").then(json<Region[]>),

  connections: () => fetch("/v1/connections").then(json<Connection[]>),

  createConnection: (c: Partial<Connection>) =>
    post("/v1/connections", c).then(json<Connection>),

  deleteConnection: (name: string) =>
    fetch(`/v1/connections/${encodeURIComponent(name)}`, { method: "DELETE" })
      .then(noContent),

  discover: (src: JobSource, limit = 200) =>
    post(`/v1/discoveries?limit=${limit}`, src).then(json<Discovery>),

  sourceKinds: () => fetch("/v1/source-kinds").then(json<SourceKind[]>),

  catalogs: () => fetch("/v1/catalogs").then(json<CatalogRef[]>),

  createCatalog: (c: Partial<CatalogRef>) =>
    post("/v1/catalogs", c).then(json<CatalogRef>),

  browseCatalog: (name: string, opts: { namespace?: string; table?: string } = {}) => {
    const q = new URLSearchParams();
    if (opts.namespace) q.set("namespace", opts.namespace);
    if (opts.table) q.set("table", opts.table);
    const qs = q.toString();
    return fetch(`/v1/catalogs/${encodeURIComponent(name)}/browse${qs ? `?${qs}` : ""}`)
      .then(json<CatalogBrowse>);
  },

  connectionTables: (name: string) =>
    fetch(`/v1/connections/${encodeURIComponent(name)}/tables`)
      .then(json<{ tables: TableRef[]; listable: boolean; detail: string | null }>),

  classify: (regions: string[], src: JobSource, maxRows = 200) =>
    post("/v1/classifications", { regions, ...src, max_rows: maxRows })
      .then(json<ClassifyResult>),

  licence: () => fetch("/v1/licence").then(json<Licence>),

  /** §4.4: a deliberate act, recorded with identity. The timestamp is stamped
   *  by the server — evidence a caller can choose the value of is not evidence. */
  acknowledgeDowngrade: (draft: string, column: string, acknowledgedBy: string) =>
    post(`/v1/drafts/${encodeURIComponent(draft)}/acknowledge-downgrade`,
      { column, acknowledged_by: acknowledgedBy })
      .then(json<{ column: string; acknowledged: Downgrade }>),

  drafts: () => fetch("/v1/drafts").then(json<Draft[]>),

  saveDraft: (d: Draft) =>
    fetch(`/v1/drafts/${encodeURIComponent(d.name)}`, {
      method: "PUT",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(d),
    }).then(json<Draft>),

  dqSuggest: (fields: Field[], proposals: Proposal[]) =>
    post("/v1/dq/suggest", { fields, proposals })
      .then(json<{ suggestions: DQSuggestion[] }>),

  dqValidate: (rules: unknown[], fields: Field[]) =>
    post("/v1/dq/validate", { rules, fields })
      .then(json<{ ok: boolean; problems: DQProblem[] }>),

  mapping: (name: string) =>
    fetch(`/v1/drafts/${encodeURIComponent(name)}/mapping`).then(json<ColumnMapping>),

  browse: (path?: string) =>
    fetch(`/v1/fs/browse${path ? `?path=${encodeURIComponent(path)}` : ""}`)
      .then(json<BrowseListing>),

  discoverContracts: (signal?: AbortSignal) =>
    fetch("/v1/contracts/discover", { signal })
      .then(json<DiscoveredContract[]>),

  remote: () => fetch("/v1/remote").then(json<Remote>),

  saveRemote: (r: Omit<Remote, "configured" | "credential">) =>
    fetch("/v1/remote", {
      method: "PUT",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(r),
    }).then(json<Remote>),

  forgetRemote: () =>
    fetch("/v1/remote", { method: "DELETE" }).then(noContent),

  publish: (name: string, body: { mode: "push" | "pr"; message?: string;
                                  branch?: string }) =>
    post(`/v1/drafts/${encodeURIComponent(name)}/publish`, body)
      .then(json<Published>),

  importContract: (path: string, name?: string) =>
    post("/v1/drafts/import", { path, name })
      .then(json<{ draft: Draft; notes: string[] }>),

  deleteDraft: (name: string) =>
    fetch(`/v1/drafts/${encodeURIComponent(name)}`, { method: "DELETE" })
      .then(noContent),

  renderContract: (name: string) =>
    fetch(`/v1/drafts/${encodeURIComponent(name)}/contract`).then(json<ContractResult>),

  // The OS folder chooser, opened by the local API. The browser's own picker
  // withholds the path, and the path is the whole point.
  // Opened as a job rather than awaited: the dialog waits for a person, and a
  // request that waits with it is abandoned by the browser long before the
  // person has decided.
  startChoose: (kind: "file" | "folder", prompt?: string) =>
    fetch(`/v1/fs/choose-folder?kind=${kind}${prompt ? `&prompt=${encodeURIComponent(prompt)}` : ""}`,
      { method: "POST" }).then(json<{ ticket: string }>),

  chooseResult: (ticket: string) =>
    fetch(`/v1/fs/choose-folder/${encodeURIComponent(ticket)}`)
      .then(json<{ status: "pending" | "done" | "cancelled" | "unavailable";
                   path?: string; detail?: string }>),

  // Onboarding a whole schema: proposed in the background, polled, reviewed
  // table by table, then generated into drafts.
  startOnboarding: (body: OnboardingStart) =>
    post("/v1/onboardings", body).then(json<OnboardingSummary>),
  onboardings: () => fetch("/v1/onboardings").then(json<OnboardingSummary[]>),
  onboarding: (id: string) =>
    fetch(`/v1/onboardings/${encodeURIComponent(id)}`).then(json<Onboarding>),
  deleteOnboarding: (id: string) =>
    fetch(`/v1/onboardings/${encodeURIComponent(id)}`, { method: "DELETE" }).then(noContent),
  reviewTable: (id: string, table: string, body: TableReview) =>
    fetch(`/v1/onboardings/${encodeURIComponent(id)}/tables/${encodeURIComponent(table)}`, {
      method: "PUT",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
    }).then(json<OnboardTable>),
  generateOnboarding: (id: string, body: { tables?: string[]; write_to?: string | null }) =>
    post(`/v1/onboardings/${encodeURIComponent(id)}/generate`, body).then(json<GenerateResult>),
  orchestra: () => fetch("/v1/orchestra").then(json<OrchestraState>),
  registerOnboarding: (id: string, tables: string[] = []) =>
    post(`/v1/onboardings/${encodeURIComponent(id)}/register`, { tables })
      .then(json<{ registered: number; failed: number; results: { table: string; ok: boolean; error?: string; job_id?: string; incremental?: boolean }[] }>),
  runOnboarding: (id: string, tables: string[] = []) =>
    post(`/v1/onboardings/${encodeURIComponent(id)}/run`, { tables })
      .then(json<{ requested: number; results: { table: string; ok: boolean; error?: string }[] }>),
  onboardingRuns: (id: string) =>
    fetch(`/v1/onboardings/${encodeURIComponent(id)}/runs`).then(json<{ configured: boolean; runs: Record<string, PipelineRun> }>),

  // Writes the contract to a file — the artifact artio-run executes, and the
  // one version control can hold. Rendering alone only put YAML on screen.
  writeContract: (name: string, path: string) =>
    fetch(`/v1/drafts/${encodeURIComponent(name)}/write`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ path }),
    }).then(json<WriteResult>),
};

export type WriteResult = {
  name: string;
  path: string;
  bytes: number;
  sha256: string;
  replaced: boolean;
};

export type OrchestraState = {
  configured: boolean; missing: string[]; url: string | null;
  project: string | null; environment: string | null;
};

/** What artio-run recorded about a run beyond Orchestra's status. A run can
 *  be FAILED in Orchestra and still have committed its rows (artio-run exits
 *  3 when only the evidence or checkpoint is outstanding); this says which. */
export type RunDelivery = {
  data: "not_committed" | "incomplete" | "committed" | "nothing_to_commit" | string;
  checkpoint: "not_applicable" | "pending" | "published" | string;
  evidence: "not_requested" | "pending" | "delivered" | "failed" | string;
  rows_must_not_be_resent: boolean;
  guidance?: string | null;
};

/** One data-quality verdict. not_applicable is a first run with nothing to
 *  compare; indeterminate is a comparison that could not be made — never a pass. */
export type DQVerdict = {
  check: string;
  verdict: "pass" | "warn" | "fail" | "not_applicable" | "indeterminate" | string;
  detail?: string; reason?: string; on_fail?: string;
};

export type PipelineRun = {
  status: string; started_at: string; finished_at?: string | null;
  correlation_id?: string | null; rows: number | null;
  delivery?: RunDelivery | null;
  dq?: DQVerdict[];
};

export type OnboardingStart = {
  connection: string;
  schema: string;
  tables?: string[];
  regions: string[];
  catalog: string | null;
  namespace: string;
  name_prefix: string;
  landed_prefix: string | null;
  subject_type: string;
  schedule?: string | null;
};

export type OnboardingSummary = {
  id: string;
  connection: string;
  schema: string;
  status: "proposing" | "ready" | "failed";
  detail: string | null;
  created_at: string;
  created_by: string | null;
  tables: number;
  counts: Record<string, number>;
};

/** A tokenization column as the contract carries it. */
export type OnboardColumn = {
  name: string;
  class: string;
  mode: string;
  classified_by?: string | null;
  tweak_scope?: string;
  mask_keep_last?: number;
  subject_column?: string;
  subject_type?: string;
  determinism?: string;
  acknowledged_by?: string;
  acknowledged_at?: string;
};

export type DeltaCandidate = { column: string; score: number; basis: string };

export type OnboardTable = {
  table: string;
  name: string;
  dest_table: string;
  status: "proposing" | "proposed" | "failed" | "confirmed" | "generated";
  error?: string | null;
  fields?: Field[];
  rows_sampled?: number;
  warnings?: string[];
  classification?: Proposal[];
  keys?: { proposed: string[]; basis: string; note: string; alternatives: string[][] };
  delta?: { proposed: string | null; basis: string; candidates: DeltaCandidate[] };
  load?: { proposed: string; explained: string };
  decision?: { keys: string[]; delta: string | null; load_mode: LoadMode; columns: OnboardColumn[] };
  attention?: string[];
  blocking?: string[];
  confirmed_by?: string | null;
  confirmed_at?: string | null;
  generated?: { draft: string; at: string; ok: boolean; written: string | null } | null;
  registered?: { job_id: string; at: string; incremental: boolean; schedule: string; contract: string } | null;
};

export type LoadMode = "upsert" | "append" | "snapshot";

export type Onboarding = {
  id: string;
  connection: string;
  schema: string;
  regions: string[];
  defaults: Record<string, string | null>;
  created_at: string;
  created_by: string | null;
  status: "proposing" | "ready" | "failed";
  detail: string | null;
  keys_available: boolean;
  tables: OnboardTable[];
  summary: OnboardingSummary;
};

export type TableReview = {
  keys: string[];
  delta: string | null;
  load_mode: LoadMode | null;
  columns?: OnboardColumn[];
  acknowledge_downgrade?: string[];
  confirm?: boolean;
};

export type GenerateResult = {
  id: string;
  generated: number;
  failed: number;
  results: {
    table: string; name?: string; ok: boolean; error?: string;
    validation?: { ok: boolean; errors?: string[]; [k: string]: unknown };
    warnings?: string[];
    written?: WriteResult;
  }[];
};
