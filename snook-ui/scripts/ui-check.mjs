/* Loads the running UI in a real browser and checks what is on the screen.
 *
 *   npm run check:ui [base]        default http://localhost:5199
 *
 * check:client proves the API calls behind the buttons work. This proves the
 * buttons are there, that every page renders, and that nothing throws on the
 * way — the class of problem neither tsc nor vite build can see, because a
 * component that renders nothing typechecks perfectly.
 *
 * Screenshots of every page land in the temp dir and are named in the output,
 * so a failure can be looked at rather than guessed about.
 */
import { chromium } from "playwright";
import path from "node:path";
import os from "node:os";

const BASE = process.argv[2] ?? "http://localhost:5199";
const SHOTS = path.join(os.tmpdir(), "snook-ui-check");

let pass = 0, fail = 0;
const ok = (label, cond, detail = "") => {
  console.log(`${cond ? "  ok  " : "  FAIL"}  ${label}${detail ? "  -> " + detail : ""}`);
  cond ? pass++ : fail++;
};

const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 1440, height: 1000 } });

// Anything the browser complains about, collected for the whole run. A page
// that renders while shouting in the console is not a page that works.
const noise = [];
page.on("console", (m) => {
  if (m.type() === "error") noise.push(`console: ${m.text().slice(0, 160)}`);
});
page.on("pageerror", (e) => noise.push(`threw: ${e.message.slice(0, 160)}`));
page.on("requestfailed", (r) => {
  const u = r.url();
  if (u.startsWith(BASE)) noise.push(`request failed: ${u.slice(BASE.length)}`);
});

async function go(nav) {
  if (nav) {
    // The nav label sits beside an icon glyph, so the accessible name is not
    // the label alone.
    await page.locator(".nav-item", { hasText: nav }).first().click();
  }
  await page.waitForTimeout(400);
  const file = path.join(SHOTS, `${(nav || "start").toLowerCase()}.png`);
  await page.screenshot({ path: file, fullPage: true });
  return file;
}

const shown = (text) =>
  page.getByText(text, { exact: false }).first().isVisible().catch(() => false);

// Asserting on text alone matched the prose: the paragraph under "Paths
// elsewhere" ends "runs the same everywhere", so a check for the heading passed
// with the heading deleted. Headings are asserted as headings.
const heading = (name) =>
  page.getByRole("heading", { name }).first().isVisible().catch(() => false);

try {
  await page.goto(BASE, { waitUntil: "networkidle", timeout: 30_000 });
  ok("the app loads", await page.getByRole("heading").first().isVisible());

  // --- Pipelines -----------------------------------------------------------
  await go("Pipelines");
  ok("Pipelines: opening by browsing is offered at the top level",
    await page.getByRole("button", { name: /Open existing/ }).isVisible());

  // --- Sources -------------------------------------------------------------
  await go("Sources");
  ok("Sources: the source type list is populated",
    (await page.locator("select").first().locator("option").count()) > 1);
  ok("Sources: Read schema is present",
    await page.getByRole("button", { name: /Read schema/ }).isVisible());
  // It is disabled until a source is described, and it has to say why.
  const readDisabled = await page.getByRole("button", { name: /Read schema/ })
    .isDisabled();
  ok("Sources: a disabled Read schema says what it needs",
    !readDisabled || (await shown("Needs")), "no hint beside the button");

  // --- Classify ------------------------------------------------------------
  await go("Classify");
  ok("Classify: the run button is present",
    await page.getByRole("button", { name: /Run classification/ }).isVisible());

  // --- Contract ------------------------------------------------------------
  const contractShot = await go("Contract");
  ok("Contract: destination section renders", await shown("Where it lands"));
  ok("Contract: mirrors section renders", await shown("Also write to"));
  ok("Contract: mirrors can be added",
    await page.getByRole("button", { name: /Add location/ }).isVisible());
  ok("Contract: per-environment paths render", await shown("Paths elsewhere"));
  ok("Contract: an environment can be added",
    await page.getByRole("button", { name: /Add environment/ }).isVisible());
  // Both were missed on screen for having no heading, only a grey eyebrow.
  ok("Contract: mirrors carry a heading like every other panel",
    await heading(/One destination|more location/));
  ok("Contract: per-environment paths carry a heading",
    await heading(/Same everywhere|environment/));

  // --- adding a mirror actually adds a row ---------------------------------
  await page.getByRole("button", { name: /Add location/ }).click();
  await page.waitForTimeout(200);
  ok("Contract: Add location produces an input to type into",
    await page.getByPlaceholder("gs://dr/customer").isVisible());

  console.log(`\n  screenshots: ${SHOTS}`);
  console.log(`  last: ${contractShot}`);
} catch (e) {
  ok("the run completed", false, e.message.split("\n")[0]);
} finally {
  ok("the browser reported nothing", noise.length === 0,
    noise.slice(0, 4).join(" | "));
  await browser.close();
}

console.log(`\n  ${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
