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
  credential?: "resolved" | "env-missing" | "runtime" | "missing" | "not-required";
};

export type Discovery = {
  connection: string;
  decoder: string;
  columns: string[];
  row_count: number;
  warnings: string[];
};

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

async function json<T>(res: Response): Promise<T> {
  if (!res.ok) {
    let detail = await res.text();
    try {
      detail = JSON.parse(detail).detail ?? detail;
    } catch {
      /* plain text body */
    }
    throw new Error(detail);
  }
  return res.json() as Promise<T>;
}

const post = (url: string, body: unknown) =>
  fetch(url, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });

export const api = {
  regions: () => fetch("/v1/regions").then(json<Region[]>),

  connections: () => fetch("/v1/connections").then(json<Connection[]>),

  createConnection: (c: Partial<Connection>) =>
    post("/v1/connections", c).then(json<Connection>),

  deleteConnection: (name: string) =>
    fetch(`/v1/connections/${encodeURIComponent(name)}`, { method: "DELETE" }),

  discover: (connection: string, limit = 200) =>
    post(`/v1/discoveries?connection=${encodeURIComponent(connection)}&limit=${limit}`, {})
      .then(json<Discovery>),

  classify: (regions: string[], connection: string, maxRows = 200) =>
    post("/v1/classifications", { regions, connection, max_rows: maxRows })
      .then(json<ClassifyResult>),

  contract: (columns: unknown[], vault: string) =>
    post("/v1/contracts/tokenization", { vault, columns, luhn_scan: "fail" })
      .then(json<{ review_required: string; tokenization: unknown }>),
};
