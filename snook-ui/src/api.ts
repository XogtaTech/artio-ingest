export type Region = {
  code: string;
  name: string;
  entities: string[];
  actionable_entities: string[];
  recognizer_count: number;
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
  columns: Proposal[];
};

async function json<T>(res: Response): Promise<T> {
  if (!res.ok) throw new Error(`${res.status} ${await res.text()}`);
  return res.json() as Promise<T>;
}

export const api = {
  regions: () => fetch("/v1/regions").then(json<Region[]>),

  classify: (regions: string[], csvText: string, maxRows = 200) =>
    fetch("/v1/classifications", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ regions, csv_text: csvText, max_rows: maxRows }),
    }).then(json<ClassifyResult>),

  contract: (columns: unknown[], vault: string) =>
    fetch("/v1/contracts/tokenization", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ vault, columns, luhn_scan: "fail" }),
    }).then(json<{ review_required: string; tokenization: unknown }>),
};
