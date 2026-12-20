// Onboard a database schema through the Artio Ingest UI, in a real browser,
// the way a person who knows the data would, and photograph every step.
//
//   node ui/onboard-journey.mjs onboard <spec.json> <shots dir>
//   node ui/onboard-journey.mjs rerun   <spec.json> <shots dir>
//
// onboard: open Onboard schema, choose the connection, the schema and the
// tables, set what every table shares, propose. Then, table by table, what the
// data's owner knows: each sensitive column's class and protection (columns
// the classifier did not find are classified by hand; ones it flagged that
// are not sensitive are cleared), the column that says a row changed, and
// Confirm. Then Generate, Register in Orchestra, Run now, and wait for every
// pipeline's run. rerun: open the same review and Run now again — after the
// source has changed, this is the incremental run.
//
// The spec (ehr.py spec writes one) says only what a person would decide.
// Everything else on the page is the product's own proposal, left as it is.
// The last line printed is JSON: each table's run status and rows read.
import { createRequire } from "node:module";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const UI_DIR = path.resolve(HERE, "../../../artio-ingest-ui");
const { chromium } = createRequire(path.join(UI_DIR, "package.json"))("playwright");

const UI = process.env.ARTIO_INGEST_UI ?? "http://127.0.0.1:5173/";
const API = process.env.ARTIO_INGEST_API ?? "http://127.0.0.1:8081";
const [mode, specPath, shots] = process.argv.slice(2);
if (!["onboard", "rerun"].includes(mode) || !specPath || !shots) {
  console.error("usage: onboard-journey.mjs onboard|rerun <spec.json> <shots dir>");
  process.exit(2);
}
const spec = JSON.parse(fs.readFileSync(specPath, "utf8"));
fs.mkdirSync(shots, { recursive: true });
const log = (m) => console.log(`${new Date().toTimeString().slice(0, 8)} ${m}`);
const api = async (p) => (await fetch(API + p)).json();
const base = (q) => q.split(".").pop().toLowerCase();
// How long reading the schema and proposing may take, in seconds. An engine
// emulated on this machine (Db2 on Apple silicon) needs far longer than one
// running natively; onboard.sh sets it per kind.
const PROPOSE_S = Number(process.env.JOURNEY_PROPOSE_TIMEOUT ?? 600);

/** A string matched literally inside a RegExp: every metacharacter escaped,
 *  so a table or column name such as SYS$LOG or AMT(USD) means itself. */
const esc = (s) => String(s).replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/** A form field by its label's leading words. A select's accessible name
 *  carries the option it shows, so an exact name match never finds it. */
const field = (page, label) => page.locator("label")
  // nosemgrep: javascript.lang.security.audit.detect-non-literal-regexp.detect-non-literal-regexp -- label is a string literal at each field() call below, escaped by esc(); anchored, no nested quantifier
  .filter({ hasText: new RegExp(`^\\s*${esc(label)}`) }).locator("select, input").first();

let shot = 0;
async function snap(page, name) {
  shot += 1;
  await page.screenshot({ path: path.join(shots, `${String(shot).padStart(2, "0")}-${name}.png`), fullPage: true });
}

/** Do something that saves one table's review, and wait for the save. */
async function saving(page, act) {
  const done = page.waitForResponse((r) => r.request().method() === "PUT"
    && r.url().includes("/v1/onboardings/") && r.url().includes("/tables/"), { timeout: 60_000 });
  await act();
  const r = await done;
  if (!r.ok()) throw new Error(`review refused: ${await r.text()}`);
  await page.waitForTimeout(150);
}

async function rowOf(page, table) {
  return page.locator("table.onboard-table > tbody > tr").filter({
    // nosemgrep: javascript.lang.security.audit.detect-non-literal-regexp.detect-non-literal-regexp -- table is base() of a qualified name from the <spec.json> ehr.py wrote, escaped by esc()
    has: page.locator("button.link-button.mono", { hasText: new RegExp(`(^|[\\s.])${esc(table)}$`, "i") }),
  }).first();
}

async function reviewTable(page, qualified, want) {
  const t = base(qualified);
  let row = await rowOf(page, t);
  await row.locator("button.link-button.mono").click();
  const detail = page.locator("tr.onboard-detail");
  await detail.waitFor();
  const changes = [];

  // The columns, as the owner knows them. Re-read after every save: a save
  // re-renders the table.
  const names = (await detail.locator("tbody > tr > td.mono:first-child").allInnerTexts())
    .map((s) => s.replace(/[🔑⟳]/gu, "").trim());
  for (const ui of names) {
    const desired = want.columns[ui.toLowerCase()];
    // nosemgrep: javascript.lang.security.audit.detect-non-literal-regexp.detect-non-literal-regexp -- ui is a column name read off the review table this journey drives, escaped by esc()
    const tr = detail.locator("tbody > tr").filter({ has: page.locator("td.mono:first-child", { hasText: new RegExp(`^${esc(ui)}\\b`) }) }).first();
    const cls = tr.locator(`select[aria-label="Class for ${ui}"]`);
    const has = await cls.count() > 0;
    if (desired && !has) {
      await saving(page, () => tr.getByRole("button", { name: "classify…" }).click());
      changes.push(`${ui}: classified by hand`);
    }
    if (desired) {
      const [c, m] = desired;
      if ((await tr.locator(`select[aria-label="Class for ${ui}"]`).inputValue()) !== c) {
        await saving(page, () => tr.locator(`select[aria-label="Class for ${ui}"]`).selectOption(c));
        changes.push(`${ui}: class ${c}`);
      }
      if ((await tr.locator(`select[aria-label="Protection for ${ui}"]`).inputValue()) !== m) {
        await saving(page, () => tr.locator(`select[aria-label="Protection for ${ui}"]`).selectOption(m));
        changes.push(`${ui}: ${m}`);
      }
    } else if (has) {
      await saving(page, () => tr.getByRole("button", { name: "not sensitive" }).click());
      changes.push(`${ui}: not sensitive`);
    }
  }

  // The column that says a row changed.
  row = await rowOf(page, t);
  const delta = row.locator(`select[aria-label="Delta column for ${qualified}"]`);
  const options = await delta.locator("option").evaluateAll((os) => os.map((o) => o.value));
  const target = want.delta ? options.find((v) => v.toLowerCase() === want.delta) ?? null : "";
  if (target === null) throw new Error(`${qualified}: no column ${want.delta} to choose as the delta`);
  if ((await delta.inputValue()) !== target) {
    await saving(page, () => delta.selectOption(target));
    changes.push(`delta ${target || "none"}`);
  }

  // The key the table declares should be what was proposed.
  const keys = (await row.locator("td:nth-child(2) .pill").allInnerTexts()).map((s) => s.replace("×", "").trim().toLowerCase());
  if (want.key && !(keys.length === 1 && keys[0] === want.key)) {
    throw new Error(`${qualified}: the key proposed is [${keys}], the table's is ${want.key}`);
  }
  if (shot < 6) await snap(page, `review-${t}`);
  await row.locator("button.link-button.mono").click();   // fold it away again

  row = await rowOf(page, t);
  const confirm = row.getByRole("button", { name: "Confirm", exact: true });
  if (await confirm.isDisabled()) {
    throw new Error(`${qualified}: cannot be confirmed: ${await confirm.getAttribute("title")}`);
  }
  await saving(page, () => confirm.click());
  return changes;
}

async function currentId() {
  const all = await api("/v1/onboardings");
  const o = all.find((x) => x.connection === spec.connection && x.schema === spec.schema);
  if (!o) throw new Error(`no onboarding of ${spec.connection} ${spec.schema}`);
  return o.id;
}

/** Run now, then wait until each registered pipeline has a newer, finished run. */
async function runAndWait(page, id) {
  const before = (await api(`/v1/onboardings/${id}/runs`)).runs;
  const run = page.getByRole("button", { name: /^Run \d+ now$/ });
  const posted = page.waitForResponse((r) => r.url().endsWith(`/v1/onboardings/${id}/run`));
  await run.click();
  const res = await (await posted).json();
  log(`${res.requested} runs requested from Artio Orchestra`);
  const t0 = Date.now();
  const limit = Number(process.env.JOURNEY_TIMEOUT ?? 3600) * 1000;
  for (;;) {
    const now = (await api(`/v1/onboardings/${id}/runs`)).runs;
    const tables = Object.keys(now);
    const fresh = tables.filter((t) => now[t].started_at !== before[t]?.started_at
      && ["SUCCESS", "FAILED", "TIMED_OUT", "CANCELLED", "LOST"].includes(now[t].status));
    if (fresh.length >= res.requested) {
      await page.getByRole("button", { name: "refresh" }).click();
      await page.waitForTimeout(800);
      await snap(page, "runs");
      return now;
    }
    if (Date.now() - t0 > limit) throw new Error(`runs not finished after ${limit / 1000}s`);
    await new Promise((r) => setTimeout(r, 5000));
  }
}

// On Linux the browser starts without a GPU process. Under WSL its GPU
// process reaches the Windows host's GPU through /dev/dxg, and on a headless
// host that stalls the first frame for a minute and a half: every click then
// waits out its 30s for the page to settle, and the journey stops at its
// first. A headless journey draws nothing a GPU is needed for.
const browser = await chromium.launch(process.platform === "linux" ? { args: ["--disable-gpu", "--disable-software-rasterizer"] } : {});
const page = await browser.newPage({ viewport: { width: 1500, height: 1000 } });
page.on("pageerror", (e) => log(`page error: ${e}`));
page.on("console", (m) => { if (m.type() === "error") log(`console error: ${m.text()}`); });
let failed = false;
try {
  await page.goto(UI, { waitUntil: "networkidle" });
  // The console has come up blank once (WSL, a freshly started Vite: nothing
  // rendered, no error). A person would load it again, so the journey does,
  // once, and says so: a page that stays blank still fails.
  const onboard = page.getByRole("button", { name: "Onboard schema" }).first();
  try { await onboard.waitFor({ timeout: 30000 }); }
  catch {
    log(`the console came up without its page (${(await page.content()).length} bytes); loading it again`);
    await page.reload({ waitUntil: "networkidle" });
  }
  await onboard.click();
  let id;
  if (mode === "onboard") {
    await field(page, "Connection").selectOption(spec.connection);
    // The schema list arrives once the connection's tables have been read.
    await page.locator(`label:has-text("Schema") option[value="${spec.schema}"]`).first().waitFor({ state: "attached", timeout: PROPOSE_S * 1000 });
    await field(page, "Schema").selectOption(spec.schema);
    await field(page, "Tables matching").fill(spec.pattern);
    await field(page, "Catalog").selectOption(spec.catalog);
    await field(page, "Namespace").fill(spec.namespace);
    await field(page, "Pipeline name prefix").fill(spec.prefix);
    await field(page, "Encryption subject").fill(spec.subject_type);
    await snap(page, "start");
    const started = page.waitForResponse((r) => r.request().method() === "POST" && r.url().endsWith("/v1/onboardings"));
    await page.locator(".topbar-actions .primary-button").click();
    id = (await (await started).json()).id;
    log(`proposing ${spec.schema} on ${spec.connection} (${id})`);
    await page.getByText(/ready to confirm/).waitFor({ timeout: PROPOSE_S * 1000 });
    const ob = await api(`/v1/onboardings/${id}`);
    const failedTables = ob.tables.filter((t) => t.status === "failed");
    if (failedTables.length) throw new Error(`could not read: ${failedTables.map((t) => `${t.table}: ${t.error}`).join("; ")}`);
    log(`${ob.tables.length} tables proposed`);
    await snap(page, "proposed");
    for (const t of ob.tables) {
      const want = spec.tables[base(t.table)];
      if (!want) throw new Error(`${t.table} is not in the spec`);
      const changes = await reviewTable(page, t.table, want);
      log(`  ${t.table}: confirmed${changes.length ? ` after ${changes.join(", ")}` : " as proposed"}`);
    }
    await snap(page, "confirmed");
    const gen = page.waitForResponse((r) => r.url().endsWith(`/v1/onboardings/${id}/generate`));
    await page.locator(".topbar-actions .primary-button").click();
    const g = await (await gen).json();
    log(`generated ${g.generated} valid, ${g.failed} not`);
    if (g.failed) throw new Error(`not generated: ${JSON.stringify(g.results.filter((r) => !r.ok))}`);
    const reg = page.waitForResponse((r) => r.url().endsWith(`/v1/onboardings/${id}/register`));
    await page.getByRole("button", { name: "Register in Orchestra" }).click();
    const rg = await (await reg).json();
    log(`registered ${rg.registered} in Artio Orchestra, ${rg.failed} not`);
    if (rg.failed) throw new Error(`not registered: ${JSON.stringify(rg.results.filter((r) => !r.ok))}`);
    await snap(page, "registered");
  } else {
    id = await currentId();
    const earlier = page.locator("tr").filter({ hasText: spec.connection }).filter({ hasText: spec.schema || "" }).first();
    await earlier.getByRole("button", { name: "Open" }).click();
    await page.getByRole("button", { name: /^Run \d+ now$/ }).waitFor();
  }
  const runs = await runAndWait(page, id);
  const bad = Object.entries(runs).filter(([, r]) => r.status !== "SUCCESS");
  for (const [t, r] of Object.entries(runs)) log(`  ${t}: ${r.status.toLowerCase()}, ${r.rows ?? "?"} rows read`);
  if (bad.length) failed = true;
  console.log(JSON.stringify({ id, runs }));
} catch (e) {
  failed = true;
  log(`journey stopped: ${e.message}`);
  await snap(page, "stopped").catch(() => {});
} finally {
  await browser.close();
}
process.exit(failed ? 1 : 0);
