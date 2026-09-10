/* Explicit, in-memory test transport. Never imported by the application.
 * These responses test client/UI behavior, not backend validation or policy. */
import { build } from "esbuild";
import { fileURLToPath } from "node:url";

const bundle = await build({
  entryPoints: [fileURLToPath(new URL("../src/api.ts", import.meta.url))],
  bundle: true, format: "esm", platform: "neutral", write: false, logLevel: "silent",
});
const { emptyDraft } = await import(`data:text/javascript;base64,${Buffer.from(bundle.outputFiles[0].text).toString("base64")}`);

export function createFixtureApi({ admin = true } = {}) {
  const drafts = new Map(Array.from({ length: 26 }, (_, i) => {
    const name = i === 0 ? "ui-kafka" : `fixture-pipeline-${String(i).padStart(2, "0")}`;
    return [name, { ...emptyDraft(name), source_format: "csv", source_path: "/fixture/source.csv",
      dest_table: i < 18 ? "raw.fixture" : null,
      updated_at: new Date(Date.UTC(2026, 8, 9, 12, 0, -i * 60)).toISOString() }];
  }));
  const connections = new Map();
  const requests = [];
  const columns = [
    { column: "email", entity: "EMAIL_ADDRESS", class: "pii", mode: "mask", basis: "values",
      hit_rate: 1, mean_score: 0.99, name_entities: ["EMAIL_ADDRESS"], agreement: "agree", free_text: false, note: "" },
    { column: "card_number", entity: "CREDIT_CARD", class: "pci", mode: "fpe", basis: "values",
      hit_rate: 1, mean_score: 0.98, name_entities: ["CREDIT_CARD"], agreement: "agree", free_text: false, note: "" },
    ...["record_id", "batch_id", "region_code"].map((column) => ({ column,
      entity: null, class: null, mode: null, basis: "none", hit_rate: 0, mean_score: 0,
      name_entities: [], agreement: "none", free_text: false, note: "" })),
  ];
  const fields = columns.map((c) => ({ name: c.column, type: "string", nullable: false }));
  const found = Array.from({ length: 12 }, (_, i) => ({ name: `fixture-contract-${i}`,
    path: `/fixture/contract-${i}.yaml`, source_kind: "csv", flow: "direct-ingest",
    table: "raw.fixture", tokenized_columns: 0 }));
  function handle(url, method = "GET", body = null) {
    const pathname = new URL(url, "http://fixture.invalid").pathname;
    requests.push({ pathname, method, body });
    const reply = (body, status = 200) => ({ body, status });
    const missing = () => reply({ detail: "Not found in the test fixture" }, 404);
    if (pathname === "/v1/health") return reply({ status: "ok" });
    // The role the UI draws itself around. The server enforces it regardless;
    // this is what lets the browser check exercise both views.
    if (pathname === "/v1/auth/me") return reply({
      user: admin ? "admin-user" : "author-user", admin,
      auth_mode: "basic", admin_group_configured: true });
    if (pathname === "/v1/regions") return reply(["GLOBAL", "CA"].map((code) => ({ code,
      name: code === "GLOBAL" ? "Global" : "Canada", entities: [], actionable_entities: [], recognizer_count: 1 })));
    if (pathname === "/v1/licence") return reply({ licensed: false, vault_configured: false,
      vault_uri: null, detail: "Test fixture: no licensed vault", vault_uri_env: "VAULT_URI", licence_env: "LICENCE" });
    if (pathname === "/v1/source-kinds") return reply(["csv", "copybook", "parquet"].map((kind) => ({
      kind, category: "file", source_kind: kind, connection_fields: [], job_fields: ["path"], needs_connection: false })));
    if (pathname === "/v1/catalogs") return reply([]);
    if (pathname === "/v1/connections") {
      if (method === "POST") { connections.set(body.name, body); return reply(body); }
      return reply([...connections.values()]);
    }
    if (pathname.startsWith("/v1/connections/") && method === "DELETE") {
      return connections.delete(decodeURIComponent(pathname.split("/")[3])) ? reply(null, 204) : missing();
    }
    if (pathname === "/v1/drafts") return reply([...drafts.values()]);
    if (pathname === "/v1/contracts/discover") return reply(found);
    if (pathname === "/v1/fs/browse") return reply({ path: "/fixture", parent: null,
      roots: ["/fixture"], dirs: [], files: [], truncated: false });
    if (pathname === "/v1/remote") return method === "PUT"
      ? reply({ detail: "Repository must be owner/name or workspace/repo" }, 422)
      : reply({ configured: false });
    if (pathname === "/v1/discoveries") return body.source_path || body.copybook
      ? reply({ connection: "", decoder: "csv", columns: columns.map((c) => c.column), fields,
          added_columns: [], row_count: 20, warnings: [] })
      : reply({ detail: "A file path is required" }, 422);
    if (pathname === "/v1/classifications") return reply({ review_required: "human",
      regions_used: ["GLOBAL", "CA"], recognizers_registered: 2, rows_sampled: 20,
      decoder: "csv", warnings: [], columns });
    if (pathname === "/v1/dq/suggest") return reply({ suggestions: [] });
    if (pathname === "/v1/dq/validate") return reply({ ok: true, problems: [] });
    if (pathname === "/v1/drafts/import") return missing();
    const match = pathname.match(/^\/v1\/drafts\/([^/]+)(?:\/(.+))?$/);
    if (match) {
      const name = decodeURIComponent(match[1]), operation = match[2];
      if (method === "PUT" && !operation) {
        const saved = { ...emptyDraft(name), ...body, updated_at: new Date().toISOString() };
        drafts.set(name, saved); return reply(saved);
      }
      if (method === "DELETE" && !operation) return drafts.delete(name) ? reply(null, 204) : missing();
      if (!drafts.has(name)) return missing();
      if (operation === "mapping") return reply({ columns: [], table_exists: false, catalog_error: null,
        unmatched_table_columns: [], tokenized: 0, renamed: 0, skipped: 0, added: 0, classified: 0, unprotected: 0 });
      if (operation === "contract") return reply({ name, yaml: "# Test fixture only\n", contract: {},
        validation: { validator: "fixture", ok: null, detail: "No backend validator ran" }, warnings: [] });
    }
    return reply({ detail: `Unimplemented fixture: ${method} ${pathname}` }, 501);
  }
  return { handle, requests, drafts, found };
}