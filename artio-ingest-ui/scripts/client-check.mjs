/* Exercises src/api.ts — the code every button calls — against a running API.
 *
 *   node scripts/client-check.mjs [base]      default http://localhost:5199
 *
 * Not a unit test: it needs the API up, and it talks through the dev proxy so
 * the path is the one the browser takes. It exists because the failures worth
 * catching here are not type errors. A delete that resolves on 404 typechecks
 * perfectly and leaves the row on screen with nothing said.
 *
 * It creates only zz-prefixed objects and removes them, and it fails if it
 * leaves anything behind.
 */
import { build } from "esbuild";
import { pathToFileURL } from "node:url";
import path from "node:path";
import fs from "node:fs";
import os from "node:os";

const HERE = path.dirname(new URL(import.meta.url).pathname);
const BASE = process.argv.slice(2).find((arg) => !arg.startsWith("--")) ?? "http://localhost:5199";
const fixture = process.argv.includes("--fixtures")
  ? (await import("./fixtures.mjs")).createFixtureApi() : null;
if (fixture) console.log("  FIXTURE MODE: in-memory API transport; no live backend or security validation.");
const OUT = path.join(os.tmpdir(), `artio-client-check-${process.pid}.mjs`);

await build({
  entryPoints: [path.join(HERE, "..", "src", "api.ts")],
  bundle: true, format: "esm", platform: "neutral", outfile: OUT,
  logLevel: "silent",
});

// The client uses same-origin relative URLs; node has no origin.
const realFetch = globalThis.fetch;
globalThis.fetch = (url, init) => {
  if (fixture) {
    const { body, status } = fixture.handle(String(url), init?.method ?? "GET",
      init?.body ? JSON.parse(init.body) : null);
    return Promise.resolve(new Response(status === 204 ? null : JSON.stringify(body), {
      status, headers: { "Content-Type": "application/json" },
    }));
  }
  return realFetch(typeof url === "string" && url.startsWith("/") ? BASE + url : url, init);
};

const { api } = await import(pathToFileURL(OUT).href);

let pass = 0, fail = 0;
const ok = (label, cond, detail = "") => {
  console.log(`${cond ? "  ok  " : "  FAIL"}  ${label}${detail ? "  -> " + detail : ""}`);
  cond ? pass++ : fail++;
};
const rejects = async (label, fn) => {
  try {
    await fn();
    ok(label, false, "resolved instead of rejecting");
    return null;
  } catch (e) {
    ok(label, true, e.message);
    return e;
  }
};

const CONN = "zz-check-conn";
const DRAFT = "zz-check-draft";
const draftsBefore = (await api.drafts()).map((d) => d.name);
const connsBefore = (await api.connections()).map((c) => c.name);

// --- what the app loads on startup ---------------------------------------
ok("health", (await api.health()).status === "ok");
ok("regions", (await api.regions()).length > 0);
ok("licence", typeof (await api.licence()).licensed === "boolean");
ok("source kinds", (await api.sourceKinds()).length > 0);
ok("catalogs", Array.isArray(await api.catalogs()));
ok("browse root lists something", (await api.browse()).roots.length > 0);
ok("contract discovery", Array.isArray(await api.discoverContracts()));

// --- connections: New connection, Use, Delete ----------------------------
await api.createConnection({
  name: CONN, kind: "postgres", environment: "dev", dsn_env: "ZZ_CHECK_DSN",
});
ok("created connection appears", (await api.connections()).some((c) => c.name === CONN));
await api.deleteConnection(CONN);
ok("deleted connection disappears", !(await api.connections()).some((c) => c.name === CONN));
const refused = await rejects("delete of a missing connection rejects",
  () => api.deleteConnection("zz-absent"));
ok("refusal carries its status", refused?.status === 404, String(refused?.status));

// --- drafts: Save progress, contract preview, Delete ------------------------
await api.saveDraft({
  name: DRAFT, flow: "direct-ingest", source_format: "copybook",
  copybook: "/dev/null", source_path: "/dev/null",
  encoding: "ebcdic", code_page: "cp037", record_format: "fixed",
  fields: [{ name: "card_number", type: "string", nullable: false }],
  tokenization_columns: [
    { name: "card_number", class: "pci", mode: "vault-token" }],
  dest_table: "raw.zz_check", catalog_provider: "rest",
  catalog_uri: "http://localhost:8181", load_mode: "append",
  landed_prefix: "file:///tmp/landed",
});
ok("saved draft appears", (await api.drafts()).some((d) => d.name === DRAFT));
ok("contract renders", typeof (await api.renderContract(DRAFT)).yaml === "string");
ok("mapping loads", !!(await api.mapping(DRAFT)));
await api.deleteDraft(DRAFT);
ok("deleted draft disappears", !(await api.drafts()).some((d) => d.name === DRAFT));
await rejects("delete of a missing draft rejects", () => api.deleteDraft("zz-absent"));

// --- refusals that must stay refusals ------------------------------------
await rejects("a file source with no file is refused",
  () => api.discover({ source_format: "parquet" }));
await rejects("importing a path that is not there is refused",
  () => api.importContract("/nonexistent/contract.yaml"));

// --- nothing left behind --------------------------------------------------
const draftsAfter = (await api.drafts()).map((d) => d.name);
const connsAfter = (await api.connections()).map((c) => c.name);
ok("no drafts left behind",
  JSON.stringify(draftsBefore.sort()) === JSON.stringify(draftsAfter.sort()));
ok("no connections left behind",
  JSON.stringify(connsBefore.sort()) === JSON.stringify(connsAfter.sort()));

fs.rmSync(OUT, { force: true });
console.log(`\n  ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
