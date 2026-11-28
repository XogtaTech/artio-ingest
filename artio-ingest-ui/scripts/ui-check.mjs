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
import { chromium, webkit } from "playwright";
import path from "node:path";
import os from "node:os";
import fs from "node:fs";

const HERE = path.dirname(new URL(import.meta.url).pathname);

const BASE = process.argv.slice(2).find((arg) => !arg.startsWith("--")) ?? "http://localhost:5199";
const fixture = process.argv.includes("--fixtures")
  ? (await import("./fixtures.mjs")).createFixtureApi() : null;
const SHOTS = path.join(os.tmpdir(), "artio-ingest-ui-check");

let pass = 0, fail = 0;
const ok = (label, cond, detail = "") => {
  console.log(`${cond ? "  ok  " : "  FAIL"}  ${label}${detail ? "  -> " + detail : ""}`);
  cond ? pass++ : fail++;
};

const ENGINE = process.env.BROWSER === "webkit" ? webkit : chromium;
const browser = await ENGINE.launch();
console.log(`  engine: ${process.env.BROWSER === "webkit" ? "webkit" : "chromium"}`);
const page = await browser.newPage({ viewport: { width: 1440, height: 1000 } });
await page.emulateMedia({ colorScheme: "light" });
// Let explicit reloads proceed; confirm dialogs are still dismissed by default
// unless a check installs its own one-shot handler below.
page.on("dialog", (dialog) => {
  if (dialog.type() === "beforeunload") void dialog.accept();
});
async function installFixtures(target) {
  if (!fixture) return;
  await target.route("**/v1/**", async (route) => {
    const request = route.request();
    const { body, status } = fixture.handle(request.url(), request.method(), request.postDataJSON());
    await route.fulfill({ status, contentType: "application/json", body: status === 204 ? "" : JSON.stringify(body) });
  });
}
if (fixture) console.log("  FIXTURE MODE: synthetic data, no live API or external services.");
await installFixtures(page);

// Seed a previous manual choice before React starts, then observe only theme
// storage access. Help and contract-directory persistence remain independent.
async function installThemeEnvironment(target, mode = "modern", saved = "dark") {
  await target.addInitScript(({ mode, saved }) => {
    const key = "artio-theme";
    const get = Storage.prototype.getItem;
    const set = Storage.prototype.setItem;
    const remove = Storage.prototype.removeItem;
    const clear = Storage.prototype.clear;
    set.call(localStorage, key, saved);
    const stats = window.__themeCheck = {
      reads: 0, writes: 0, adds: 0, removes: 0, active: 0,
      stored: () => get.call(localStorage, key),
    };
    Storage.prototype.getItem = function (name) {
      if (name === key) stats.reads++;
      return get.call(this, name);
    };
    Storage.prototype.setItem = function (name, value) {
      if (name === key) stats.writes++;
      return set.call(this, name, value);
    };
    Storage.prototype.removeItem = function (name) {
      if (name === key) stats.writes++;
      return remove.call(this, name);
    };
    Storage.prototype.clear = function () {
      stats.writes++;
      return clear.call(this);
    };
    const matchMedia = window.matchMedia.bind(window);
    if (mode === "absent") {
      window.matchMedia = undefined;
    } else if (mode === "throwing") {
      window.matchMedia = () => { throw new Error("Media queries unavailable"); };
    } else {
      window.matchMedia = (query) => {
        const mq = matchMedia(query);
        if (query !== "(prefers-color-scheme: dark)") return mq;
        // WebKit's no-preference emulation can retain the preceding dark
        // setting. Model an unmatched query explicitly for this fallback;
        // live light/dark transitions still use the native browser query.
        if (mode === "no-preference") return { matches: false, media: mq.media };
        const listeners = new Set();
        const add = (listener) => {
          mq.addEventListener("change", listener);
          if (!listeners.has(listener)) {
            listeners.add(listener); stats.adds++; stats.active++;
          }
        };
        const remove = (listener) => {
          mq.removeEventListener("change", listener);
          if (listeners.delete(listener)) { stats.removes++; stats.active--; }
        };
        const result = { get matches() { return mq.matches; }, media: mq.media };
        if (mode === "no-listeners") return result;
        if (mode === "legacy" || mode === "partial-modern") {
          return { ...result, get matches() { return mq.matches; },
            // Present but non-callable modern methods must not be invoked.
            ...(mode === "partial-modern" ? { addEventListener: true, removeEventListener: true } : {}),
            addListener: add, removeListener: remove };
        }
        return { ...result, get matches() { return mq.matches; },
          addEventListener: (_event, listener) => add(listener),
          removeEventListener: (_event, listener) => remove(listener) };
      };
    }
  }, { mode, saved });
}
await installThemeEnvironment(page);

// While no choice has been made the control says so, and says which way the
// system is currently pointing. Asserting the accessible name and not just the
// attribute is deliberate: the ground can be dark while the control claims
// light, and that pair is the bug worth catching.
const followingName = (theme) => `Following the system (${theme}). Switch to light.`;

async function expectTheme(target, theme, label) {
  await target.waitForFunction((expected) =>
    document.documentElement.dataset.theme === expected
      && document.querySelector(".theme-choice")?.dataset.choice === "system",
  theme);
  const control = target.getByRole("button", { name: followingName(theme), exact: true });
  ok(label, await control.isVisible()
    && await control.getAttribute("title") === followingName(theme)
    && await target.locator("html").evaluate((el) => getComputedStyle(el).colorScheme) === theme);
}

async function checkThemeStorage(target, label, saved = "dark") {
  const stats = await target.evaluate(() => ({ ...window.__themeCheck, stored: window.__themeCheck.stored() }));
  ok(label, stats.reads === 0 && stats.writes === 0 && stats.stored === saved,
    `${stats.reads} reads, ${stats.writes} writes, stored ${stats.stored}`);
}

/** The control itself: three states, a way back, and a choice that holds.
 *
 *  It ran on its own page because a press writes to storage, and every check
 *  after this one is written against a browser that has never chosen.
 *
 *  The middle assertion is the reason the control exists in this shape. A
 *  two-state toggle strands the reader off the system setting with no way
 *  back, which is why the last one was taken out rather than repaired; and a
 *  choice that a later system change silently overrides is not a choice. Both
 *  are checked here, against a real OS switch.
 */
async function checkThemeControl() {
  const probe = await browser.newPage({ viewport: { width: 1440, height: 1000 } });
  const errors = [];
  probe.on("pageerror", (e) => errors.push(e.message));
  try {
    await installFixtures(probe);
    await probe.emulateMedia({ colorScheme: "light" });
    await probe.goto(BASE, { waitUntil: "networkidle" });
    const control = () => probe.locator(".theme-choice");
    const ground = () => probe.locator("html").evaluate((el) => el.dataset.theme);
    const named = async (name) => await control().getAttribute("aria-label") === name;

    ok("Theme control: it opens following the system",
      await control().getAttribute("data-choice") === "system" && await ground() === "light");

    await control().click();
    ok("Theme control: one press pins light",
      await control().getAttribute("data-choice") === "light" && await ground() === "light"
      && await named("Theme: light. Switch to dark."));

    await control().click();
    ok("Theme control: the next press goes dark",
      await control().getAttribute("data-choice") === "dark" && await ground() === "dark"
      && await named("Theme: dark. Switch to following the system."));

    // A pinned theme outlives a change to the OS setting. Merging the two into
    // one variable is what used to lose it.
    await probe.emulateMedia({ colorScheme: "light" });
    await probe.waitForTimeout(150);
    ok("Theme control: an explicit choice survives the system changing",
      await control().getAttribute("data-choice") === "dark" && await ground() === "dark");

    await probe.reload({ waitUntil: "networkidle" });
    ok("Theme control: the choice survives a reload",
      await control().getAttribute("data-choice") === "dark" && await ground() === "dark");

    await control().click();
    ok("Theme control: a third press hands it back to the system",
      await control().getAttribute("data-choice") === "system" && await ground() === "light"
      && await named(followingName("light")));

    await probe.emulateMedia({ colorScheme: "dark" });
    await probe.waitForTimeout(150);
    ok("Theme control: back on the system, it follows again", await ground() === "dark");

    await probe.reload({ waitUntil: "networkidle" });
    await probe.emulateMedia({ colorScheme: "light" });
    await probe.waitForTimeout(150);
    ok("Theme control: handing it back is remembered as no choice at all",
      await control().getAttribute("data-choice") === "system" && await ground() === "light");

    ok("Theme control: no uncaught errors", errors.length === 0, errors.join(" | "));
  } finally {
    await probe.close();
  }
}

async function checkThemeFallbacks() {
  for (const mode of ["absent", "throwing", "no-preference", "no-listeners", "legacy", "partial-modern"]) {
    const probe = await browser.newPage({ viewport: { width: 1440, height: 1000 } });
    const errors = [];
    probe.on("pageerror", (e) => errors.push(e.message));
    try {
      await installFixtures(probe);
      await installThemeEnvironment(probe, mode);
      await probe.emulateMedia({ colorScheme: mode === "no-preference" ? "no-preference" : "dark" });
      await probe.goto(BASE, { waitUntil: "networkidle" });
      const fallback = ["absent", "throwing", "no-preference"].includes(mode);
      await expectTheme(probe, fallback ? "light" : "dark", `Theme ${mode}: correct initial system/fallback style`);
      ok(`Theme ${mode}: the app still renders`, await probe.getByRole("heading").first().isVisible());
      if (mode === "legacy" || mode === "partial-modern") {
        for (const theme of ["light", "dark", "light"]) {
          await probe.emulateMedia({ colorScheme: theme });
          await expectTheme(probe, theme, `Theme ${mode}: live ${theme}`);
        }
        const stats = await probe.evaluate(() => window.__themeCheck);
        ok(`Theme ${mode}: StrictMode cleanup leaves exactly one listener`,
          stats.adds >= 2 && stats.removes >= 1 && stats.active === 1,
          `${stats.adds} adds, ${stats.removes} removes, ${stats.active} active`);
      }
      await checkThemeStorage(probe, `Theme ${mode}: legacy dark choice ignored without storage access`);
      ok(`Theme ${mode}: no uncaught errors`, errors.length === 0, errors.join(" | "));
    } finally {
      await probe.close();
    }
  }
  // The opposite stale choice must not override an explicit system dark setting.
  const probe = await browser.newPage();
  try {
    await installFixtures(probe);
    await installThemeEnvironment(probe, "modern", "light");
    await probe.emulateMedia({ colorScheme: "dark" });
    await probe.goto(BASE, { waitUntil: "networkidle" });
    await expectTheme(probe, "dark", "Theme: initial system dark ignores saved light");
    await checkThemeStorage(probe, "Theme: the legacy saved light is neither read nor overwritten", "light");
  } finally {
    await probe.close();
  }
}

// Anything the browser complains about, collected for the whole run. A page
// that renders while shouting in the console is not a page that works.
const noise = [];
page.on("console", (m) => {
  // The browser logs every 4xx as a console error. Refusals are a tested path
  // here — several checks provoke one deliberately and then read what the page
  // said about it — and a failed request is caught on its own below.
  const text = m.text();
  if (m.type() === "error" && !/Failed to load resource/i.test(text))
    noise.push(`console: ${text.slice(0, 160)}`);
});
page.on("pageerror", (e) => noise.push(`threw: ${e.message.slice(0, 160)}`));
page.on("requestfailed", (r) => {
  // A request the page cancelled on purpose is not a failure. Leaving the
  // Pipelines page abandons its disk scan, which is the correct thing to do
  // with a walk you no longer need — WebKit reports the cancellation here,
  // Chromium does not, and only one of them can be right about it being noise.
  const why = r.failure()?.errorText ?? "";
  if (/abort|cancel/i.test(why)) return;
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
  await expectTheme(page, "light", "Theme: initial system light ignores the legacy saved dark");
  await checkThemeStorage(page, "Theme: mounting does not read or write the legacy key");

  // --- every token in tokens.css survives the cascade ----------------------
  //
  // The contrast gate reads tokens.css as text, which is the right way to
  // check a ratio and no way at all to check that the value reaches the
  // screen. It did not catch this: a second stylesheet redefined --success as
  // var(--success), a cycle, which is invalid at computed-value time and made
  // the property empty in both themes. Everything painted with it silently
  // inherited the body colour, the gate stayed green, and the file it parses
  // was correct the whole time.
  //
  // So this asks the browser instead. Declared, and non-empty once the whole
  // cascade has run, in light and in dark.
  {
    const declared = (await fs.promises.readFile(
      path.join(HERE, "..", "src", "styles", "tokens.css"), "utf8"))
      .match(/^\s*(--[a-z0-9-]+)\s*:/gmi)
      .map((line) => line.trim().replace(/\s*:$/, ""));
    const names = [...new Set(declared)];
    ok("Tokens: tokens.css declares the palette", names.length >= 15, `${names.length} names`);
    for (const theme of ["light", "dark"]) {
      const empty = await page.evaluate((list) => {
        const cs = getComputedStyle(document.documentElement);
        return list.filter((n) => cs.getPropertyValue(n).trim() === "");
      }, names);
      ok(`Tokens: every token resolves in ${theme}`, empty.length === 0,
        empty.length ? `empty: ${empty.join(", ")}` : `${names.length} checked`);
      if (theme === "light") await page.evaluate(() => { document.documentElement.dataset.theme = "dark"; });
    }
    await page.evaluate(() => { delete document.documentElement.dataset.theme; });
  }

  // --- Pipelines -----------------------------------------------------------
  await go("Pipelines");
  ok("Pipelines: opening by browsing is offered at the top level",
    await page.getByRole("button", { name: /Open existing/ }).isVisible());

  // One door. It is not clicked here: it opens a real system dialog, which
  // waits for a person and would hold this run open until one arrived.
  const doors = await page.getByRole("button", { name: /Open existing|Browse/ })
    .count();
  ok("Pipelines: there is exactly one way to open one from disk", doors === 1,
    `${doors} browse controls`);
  ok("Pipelines: and no box asking for a path typed from memory",
    (await page.getByText(/Load by path/i).count()) === 0);

  // One filter over two tables matched in both and refreshed neither in
  // particular. Each list carries the controls that act on it.
  ok("Pipelines: the drafts list filters itself",
    await page.getByLabel("Filter drafts").isVisible());
  ok("Pipelines: the files list filters itself",
    await page.getByLabel("Filter contract files").isVisible());
  await page.getByLabel("Filter drafts").fill("ui-kafka");
  await page.waitForTimeout(300);
  const left = await page.locator(".panel").first().locator("tbody tr").count();
  const untouched = await page.locator(".panel").nth(1)
    .locator("tbody tr").count();
  ok("Pipelines: filtering one list leaves the other alone",
    left === 1 && untouched === 10, `${left} drafts, ${untouched} files`);
  await page.getByLabel("Filter drafts").fill("");
  await page.waitForTimeout(250);
  ok("Pipelines: the list page carries no pipeline name of its own",
    (await page.locator(".title-field").count()) === 0);
  ok("Pipelines: and offers no save for a pipeline it is not showing",
    !(await page.getByRole("button", { name: /Save progress/ })
      .isVisible().catch(() => false)));

  // The list showed 50 and said the rest were not shown. Ten of the most
  // recent, and a pager to walk the rest.
  const drafts = page.locator(".panel").first();
  const rows = drafts.locator("tbody tr");
  const total = await rows.count();
  ok("Pipelines: ten drafts to a page", total === 10, `${total} rows`);

  const stamps = await drafts.locator("tbody tr td:nth-child(6)")
    .allTextContents();
  const times = stamps.map((t) => Date.parse(t.trim())).filter((n) => !isNaN(n));
  ok("Pipelines: the most recently updated come first",
    times.length > 1 && times.every((t, i) => i === 0 || times[i - 1] >= t),
    stamps.slice(0, 2).join(" then "));

  const firstName = (await rows.first().textContent()) ?? "";
  await drafts.getByRole("button", { name: "Next page" }).click();
  await page.waitForTimeout(200);
  const secondName = (await rows.first().textContent()) ?? "";
  ok("Pipelines: the next arrow turns the page", firstName !== secondName);
  ok("Pipelines: and the page it lands on is the one marked",
    await drafts.getByRole("button", { name: "Page 2", exact: true })
      .evaluate((el) => el.getAttribute("aria-current") === "page"));

  await drafts.getByRole("button", { name: "Previous page" }).click();
  await page.waitForTimeout(200);
  ok("Pipelines: and the back arrow returns to where it was",
    ((await rows.first().textContent()) ?? "") === firstName);

  await drafts.getByLabel("Per page").selectOption("25");
  await page.waitForTimeout(250);
  const at25 = await rows.count();
  ok("Pipelines: per page changes how many are listed", at25 === 25,
    `${at25} rows`);
  await drafts.getByLabel("Per page").selectOption("10");
  await page.waitForTimeout(200);

  // --- Sources -------------------------------------------------------------
  await go("Sources");
  ok("Sources: the source type list is populated",
    (await page.locator("select").first().locator("option").count()) > 1);
  ok("Sources: Read schema is present",
    await page.getByRole("button", { name: /Read schema/ }).isVisible());
  // The button stays live with nothing configured, and pressing it answers
  // with what is missing. A greyed control that will neither act nor explain
  // is the dead end this replaced.
  const read = page.getByRole("button", { name: /Read schema/ });
  ok("Sources: Read schema is pressable before anything is set",
    !(await read.isDisabled()));

  // A pipeline starts nameless, and the name is the file it is committed
  // under, so that is the first thing anything asks for.
  await read.click();
  await page.waitForTimeout(400);
  const noName = (await page.locator(".form-error").first().textContent()
    .catch(() => ""))?.trim() ?? "";
  ok("Sources: an unnamed pipeline is asked for its name first",
    /needs a name/i.test(noName), noName || "(nothing said)");
  const title = page.getByLabel("Pipeline name");
  ok("Sources: and the cursor is put in the name to answer it",
    await title.evaluate((el) => el === document.activeElement));

  await title.fill("check-run");
  await read.click();
  await page.waitForTimeout(500);
  const readWhy = (await page.locator(".form-error").first().textContent()
    .catch(() => ""))?.trim() ?? "";
  ok("Sources: pressing it says what is missing", /needs/i.test(readWhy),
    readWhy || "nothing said");

  // With nothing chosen, the next step is choosing what this reads. It used to
  // say "Needs a connection", which is the answer to a later question.
  ok("Sources: and names the source type as the first thing needed",
    /source type/i.test(readWhy), readWhy || "(nothing said)");

  // Two full-width panels explaining a file, stacked under a dropdown a third
  // as wide, before any file exists.
  const openBefore = await page.locator(".authoring-panel details").count();
  ok("Sources: nothing is explained before there is anything to explain",
    openBefore === 0, `${openBefore} disclosures with no source type chosen`);

  await page.locator(".form-grid select").first().selectOption("copybook");
  await page.waitForTimeout(400);
  ok("Sources: choosing a copybook brings its explanation with it",
    (await page.locator(".authoring-panel details").count()) > 0);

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

  // --- what a sweep of every page found worth keeping ---------------------
  //
  // The page must never scroll sideways. A panel holding a wide table was
  // sized by the table, so the Contract page scrolled 286px at 700px wide and
  // the table's own overflow-x never applied.
  for (const nav of ["Pipelines", "Sources", "Classify", "Contract"]) {
    await page.locator(".nav-item", { hasText: nav }).first().click();
    await page.waitForTimeout(300);
    // A placeholder is not a label: it goes away as soon as anything is typed,
    // and a screen reader never had it.
    const unlabelled = await page.$$eval("input, select, textarea", (els) =>
      els.filter((e) => e.type !== "checkbox" && e.type !== "radio" &&
                        !e.getAttribute("aria-label") && !e.id &&
                        !e.closest("label"))
        .map((e) => (e.getAttribute("placeholder") || e.tagName)));
    ok(`${nav}: every field is named`, unlabelled.length === 0,
      unlabelled.slice(0, 3).join(", "));

    // A note is a caption on a control, not an essay above it. The batch-size
    // note stood 122px over a 38px control before this was measured.
    const towering = await page.$$eval(".form-grid label", (ls) =>
      ls.map((l) => {
        const s = l.querySelector("small");
        return s && s.getBoundingClientRect().height > 40
          ? `${(l.childNodes[0]?.textContent || "").trim().slice(0, 20)}: ` +
            `${Math.round(s.getBoundingClientRect().height)}px`
          : null;
      }).filter(Boolean));
    ok(`${nav}: no note towers over its control`, towering.length === 0,
      towering.slice(0, 3).join(", "));

    // A select drawn by the OS and an input drawn by the stylesheet are not the
    // same shape. In Safari they disagreed about height and type size while
    // Chromium normalised it, so the page looked right in a check and wrong on
    // screen. Every box in a form has to be the same box.
    const shapes = await page.$$eval(
      ".form-grid input, .form-grid select, .form-grid textarea", (els) => {
        const seen = {};
        for (const e of els) {
          const s = getComputedStyle(e);
          const k = `${Math.round(e.getBoundingClientRect().height)}px/${s.fontSize}`;
          seen[k] = (seen[k] || 0) + 1;
        }
        return seen;
      });
    const kinds = Object.keys(shapes);
    ok(`${nav}: every field box is the same shape`, kinds.length <= 1,
      kinds.join(" vs "));

    // A row of buttons should be a row. Measured before this: primary and
    // secondary 34px, danger 30, one with no class at all 23, and the four rail
    // items 38/39/40 because their icon glyphs drove the line box.
    const boxes = await page.$$eval(
      ".primary-button, .secondary-button, .danger-button, .icon-button, .nav-item",
      (bs) => {
        const seen = {};
        for (const b of bs) {
          const h = Math.round(b.getBoundingClientRect().height);
          const f = getComputedStyle(b).fontSize;
          if (h) seen[`${h}px/${f}`] = (seen[`${h}px/${f}`] || 0) + 1;
        }
        return Object.keys(seen);
      });
    // Two shapes at most: the rail item and everything else.
    ok(`${nav}: buttons share their sizes`, boxes.length <= 2, boxes.join(" vs "));

    // A control sharing a row with buttons sits on the same baseline. The
    // filter box was 23px against a 34px button because .text is used in three
    // places and no stylesheet defines it.
    const ragged = await page.$$eval(
      ".topbar-actions, .inline-actions, .contract-actions", (rows) => {
        const bad = [];
        for (const row of rows) {
          // Compared within a line, not across the row: these wrap on purpose
          // — a narrow window, or a sub-choice that will not fit beside its
          // parent — and a wrapped item sitting lower is the wrap working.
          const lines = {};
          for (const el of row.querySelectorAll("button, input, select")) {
            const r = el.getBoundingClientRect();
            if (!r.height) continue;
            const line = Math.round(r.top / 8);
            (lines[line] ||= new Set()).add(Math.round(r.bottom));
          }
          for (const [, edges] of Object.entries(lines)) {
            if (edges.size > 1) bad.push([...edges].join("/"));
          }
        }
        return bad;
      });
    ok(`${nav}: controls in a row share a baseline`, ragged.length === 0,
      ragged.slice(0, 3).join(", "));

    // Field notes are off by default and warnings are not notes. The existing
    // "a disabled Read schema says what it needs" assertion is the other half:
    // it passes with the notes hidden, which is the point.
    const help = await page.evaluate(() =>
      document.documentElement.getAttribute("data-help"));
    ok(`${nav}: field notes are off until asked for`, help !== "on", String(help));
    const shownNotes = await page.$$eval(".form-grid label > small",
      (ns) => ns.filter((n) => n.offsetParent !== null).length);
    ok(`${nav}: no field note is showing`, shownNotes === 0, String(shownNotes));

    const unnamed = await page.$$eval("button", (bs) =>
      bs.filter((b) => !(b.textContent || "").trim() && !b.getAttribute("aria-label")
                       && !b.getAttribute("title")).length);
    ok(`${nav}: every button is named`, unnamed === 0, String(unnamed));
  }

  // --- the page must never scroll sideways --------------------------------
  //
  // Loaded at each width rather than resized into it. WebKit keeps a table's
  // column widths from the previous viewport, so measuring after a resize
  // reported 7px on Contract that the page does not actually have — a fresh
  // load at that width, which is how anyone opening the app arrives, is 0.
  for (const w of [1440, 1100, 900, 700, 390]) {
    await page.setViewportSize({ width: w, height: 1000 });
    await page.reload({ waitUntil: "networkidle" });
    for (const nav of ["Pipelines", "Sources", "Classify", "Contract"]) {
      await page.locator(".nav-item", { hasText: nav }).first().click();
      await page.waitForTimeout(280);
      const over = await page.evaluate(() =>
        document.documentElement.scrollWidth - document.documentElement.clientWidth);
      ok(`${nav} at ${w}px: no sideways scroll`, over <= 2, `${over}px`);
      if (w === 390) ok(`${nav}: mobile navigation keeps its text label`,
        await page.locator(".nav-item.active").evaluate((el) => parseFloat(getComputedStyle(el).fontSize) >= 12));
    }
  }
  await page.setViewportSize({ width: 1440, height: 1000 });
  await page.reload({ waitUntil: "networkidle" });

  // --- the theme actually swaps the ground --------------------------------
  const ground = () =>
    page.evaluate(() => getComputedStyle(document.body).backgroundColor);
  const light = await ground();
  // --- About ---------------------------------------------------------------
  // The mark carries the name. What the tool is belongs in About, not under
  // the logo on every screen.
  const brand = (await page.locator(".brand").textContent())?.trim() ?? "";
  ok("Rail: the mark carries the name and nothing else", brand === "Artio Ingest",
    brand || "(empty)");

  // The name is drawn in the mark's own colour, so the two read as one thing.
  const wordmark = await page.locator(".brand strong").evaluate((el) => ({
    colour: getComputedStyle(el).color,
    accent: getComputedStyle(document.documentElement)
      .getPropertyValue("--accent").trim(),
    weight: getComputedStyle(el).fontWeight,
  }));
  const asRgb = (hex) => {
    const n = parseInt(hex.slice(1), 16);
    return `rgb(${n >> 16 & 255}, ${n >> 8 & 255}, ${n & 255})`;
  };
  ok("Rail: the name is the mark's colour",
    wordmark.colour === asRgb(wordmark.accent),
    `${wordmark.colour} vs ${wordmark.accent}`);
  ok("Rail: and it is bold", Number(wordmark.weight) >= 700, wordmark.weight);

  // It fills the rail almost exactly here, which is a fit that holds on this
  // machine's font and nothing else. The name must never wrap or overflow —
  // the mark gives way instead.
  const fit = await page.locator(".brand").evaluate((el) => {
    const name = el.querySelector("strong");
    return {
      over: el.scrollWidth - Math.round(el.getBoundingClientRect().width),
      lines: Math.round(name.getBoundingClientRect().height
        / parseFloat(getComputedStyle(name).lineHeight)),
    };
  });
  ok("Rail: the brand fits without overflowing", fit.over <= 0, `${fit.over}px over`);
  ok("Rail: and the name stays on one line", fit.lines === 1, `${fit.lines} lines`);

  // About and Help are pages, not panels over the work.
  await page.getByRole("button", { name: "About", exact: true }).click();
  await page.waitForTimeout(400);
  ok("About: it is a page of its own",
    await page.getByRole("heading", { name: /About Artio Ingest/ }).isVisible());
  const aboutText = (await page.locator(".content").textContent()) ?? "";
  ok("About: it carries the trademark and copyright",
    /trademarks of XogtaTech/.test(aboutText) && /©\s*2026/.test(aboutText));
  ok("About: it states the version it was built as",
    /Version \d+\.\d+\.\d+/.test(aboutText));
  ok("About: it says what the tool does not do",
    /does not run anything/i.test(aboutText));
  ok("About: and that no credential is stored",
    /No credential is stored/i.test(aboutText));
  ok("About: it does not sit on top of an authoring page",
    (await page.locator(".title-field").count()) === 0);

  await page.getByRole("button", { name: "Help", exact: true }).click();
  await page.waitForTimeout(400);
  ok("Help: it is a page of its own",
    await page.getByRole("heading", { name: "Help" }).first().isVisible());
  const faqs = await page.locator(".disclosure summary").count();
  ok("Help: it answers the questions people arrive with", faqs >= 8,
    `${faqs} answers`);
  const first = page.locator(".disclosure").first();
  await first.locator("summary").click();
  await page.waitForTimeout(200);
  ok("Help: an answer opens where the question is",
    await first.evaluate((el) => el.hasAttribute("open")));

  await page.getByRole("button", { name: "Pipelines" }).click();
  await page.waitForTimeout(300);

  // --- Publishing ----------------------------------------------------------
  // Set up once and forgotten about, so it lives at the foot of the rail with
  // the theme and the field notes.
  // It sits with the work, after the page that writes the contract — not
  // under the status line where nobody found it.
  const gitLink = page.locator("nav .nav-item.after-rule");
  ok("Rail: publishing sits in the nav, after the authoring pages",
    await gitLink.isVisible());
  await gitLink.click();
  await page.waitForTimeout(400);
  ok("Remote: it is a page of its own",
    await page.getByRole("heading", { name: "Git remote" }).first().isVisible());

  // The one thing this panel must never grow is a box to paste a token into.
  const fields = await page.locator(".panel input, .panel select")
    .evaluateAll((els) => els.map((e) => ({
      label: e.getAttribute("aria-label")
        // Fall back to the label's own words, not the help note inside it.
        ?? (e.closest("label")?.firstChild?.textContent ?? "").trim(),
      type: e.getAttribute("type") ?? e.tagName.toLowerCase(),
    })));
  // A field that points at a token is the whole design; a field that holds
  // one is the thing being ruled out.
  const secret = fields.filter((f) => f.type === "password"
    || (/\b(token|api key|secret|password)\b/i.test(f.label)
        && !/\b(variable|file|env)\b/i.test(f.label)));
  ok("Remote: nothing asks for the token itself", secret.length === 0,
    secret.map((f) => f.label).join(", ") || "none");
  ok("Remote: it points at a variable",
    await page.getByLabel("Token variable").isVisible());
  ok("Remote: or at a file on this machine",
    await page.getByLabel("or token file").isVisible());

  // A repository that is not owner/name is refused by the API, and the panel
  // has to say so rather than looking saved.
  await page.getByLabel("Repository", { exact: true }).fill("not-a-repo");
  await page.getByRole("button", { name: "Save remote" }).click();
  await page.waitForTimeout(600);
  const said = (await page.locator(".panel .form-error").first().textContent()
    .catch(() => ""))?.trim() ?? "";
  ok("Remote: a repository that is not owner/name is refused",
    /owner\/name|workspace/i.test(said), said || "(nothing said)");
  // --- The theme control and the independent help setting ------------------
  const themeControl = page.locator(".theme-choice");
  ok("Rail: theme is a control, and a keyboard stop",
    await themeControl.evaluate((el) => el.tagName === "BUTTON" && el.tabIndex === 0
      && !el.disabled && (el.getAttribute("aria-label") ?? "").length > 0));
  // Not role=switch, and not for want of trying: a switch is on or off, and
  // this has three states. aria-checked would have to lie about one of them.
  ok("Rail: theme is a button rather than a switch, because it cycles three ways",
    await page.getByRole("switch", { name: /theme|system/i }).count() === 0
    && await themeControl.getAttribute("role") === null);
  ok("Rail: field notes remains a switch",
    await page.getByRole("switch", { name: "Field notes" }).isVisible());

  // Drawn, not spelled — and the words survive where they cost nothing.
  const icons = await page.locator(".rail-settings > *")
    .evaluateAll((bs) => bs.map((b) => ({
      words: (b.textContent ?? "").trim(),
      drawn: !!b.querySelector("svg"),
      title: b.getAttribute("title") ?? "",
      name: b.getAttribute("aria-label") ?? "",
    })));
  ok("Rail: theme and help use icons", icons.length === 2
    && icons.every((t) => t.drawn && t.words === ""),
    icons.map((t) => t.words || "(icon)").join(", "));
  ok("Rail: and each still says what it is on hover",
    icons.every((t) => t.title && t.name), icons.map((t) => t.title).join(", "));
  ok("Rail: the foot carries only the two pages you read",
    (await page.locator(".rail-footer button").allTextContents())
      .join("|") === "Help|About");
  ok("Rail: and they are centred under it",
    (await page.locator(".rail-footer")
      .evaluate((el) => getComputedStyle(el).justifyContent)) === "center");

  await page.emulateMedia({ colorScheme: "dark" });
  await expectTheme(page, "dark", "Theme: live system light to dark updates its accessible label and native controls");
  const dark = await ground();
  ok("Theme: system dark changes the page ground", light !== dark, `${light} -> ${dark}`);
  await page.screenshot({ path: path.join(SHOTS, "dark.png"), fullPage: true });
  await page.emulateMedia({ colorScheme: "light" });
  await expectTheme(page, "light", "Theme: live system dark to light restores the indicator and native controls");
  ok("Theme: system light restores the page ground", await ground() === light);
  const themeStats = await page.evaluate(() => window.__themeCheck);
  ok("Theme: modern StrictMode cleanup leaves exactly one listener",
    themeStats.adds >= 2 && themeStats.removes >= 1 && themeStats.active === 1,
    `${themeStats.adds} adds, ${themeStats.removes} removes, ${themeStats.active} active`);
  const helpSwitch = page.getByRole("switch", { name: "Field notes" });
  await helpSwitch.click();
  await page.waitForFunction(() => document.documentElement.dataset.help === "on");
  ok("Rail: field notes can still be enabled", await helpSwitch.getAttribute("aria-checked") === "true");
  await helpSwitch.click();
  await page.waitForFunction(() => document.documentElement.dataset.help === "off");
  ok("Rail: field notes can still be disabled", await helpSwitch.getAttribute("aria-checked") === "false");
  await expectTheme(page, "light", "Rail: help toggle does not change the system theme");
  await checkThemeStorage(page, "Theme: live changes and help never touch the legacy key");
  await checkThemeFallbacks();
  await checkThemeControl();

  // --- Keyboard workspace navigation --------------------------------------
  await page.reload({ waitUntil: "networkidle" });
  // Safari's default macOS preference uses Option+Tab for links. Exercise
  // full keyboard navigation, rather than asserting a browser preference.
  await page.keyboard.press(process.env.BROWSER === "webkit" ? "Alt+Tab" : "Tab");
  ok("Keyboard: skip link is the first stop", await page.getByRole("link", { name: "Skip to main content" })
    .evaluate((el) => el === document.activeElement));
  await page.keyboard.press("Enter");
  ok("Keyboard: skip link moves focus to content", await page.locator("#main-content")
    .evaluate((el) => el === document.activeElement));
  const searchTrigger = page.getByRole("button", { name: "Search pages (Cmd or Ctrl K)" });
  await searchTrigger.focus();
  await page.keyboard.press("Control+k");
  const palette = page.getByRole("dialog", { name: "Go to…" });
  ok("Palette: Ctrl+K opens a modal", await palette.isVisible()
    && await palette.evaluate((el) => el.matches(":modal")));
  ok("Palette: search receives focus", await page.getByLabel("Search pages", { exact: true })
    .evaluate((el) => el === document.activeElement));
  await page.getByLabel("Search pages", { exact: true }).fill("no-such-page");
  ok("Palette: no-results message is truthful", await palette.getByRole("status").isVisible());
  await page.keyboard.press("Escape");
  await palette.waitFor({ state: "hidden" });
  ok("Palette: Escape closes and restores focus", !(await palette.isVisible())
    && await searchTrigger.evaluate((el) => el === document.activeElement));
  await page.keyboard.press("Meta+k");
  await palette.waitFor({ state: "visible" });
  ok("Palette: Cmd+K also opens it", await palette.isVisible());
  // Tab must remain within the native dialog, including wraparound.
  let contained = true;
  for (let i = 0; i < 12; i++) {
    await page.keyboard.press("Tab");
    contained &&= await palette.evaluate((el) => el.contains(document.activeElement));
  }
  ok("Palette: Tab stays inside the modal", contained);
  await page.getByLabel("Search pages", { exact: true }).fill("source");
  await page.keyboard.press("ArrowDown");
  await page.keyboard.press("Enter");
  await page.waitForFunction(() => document.title.startsWith("Sources"));
  ok("Palette: arrow/Enter navigation changes page and title", await page.title() === "Sources · Artio Ingest");
  await page.getByLabel("Pipeline name").fill("keyboard-draft");
  await page.keyboard.press("Control+k");
  await page.getByLabel("Search pages", { exact: true }).fill("contract");
  // "Pipelines" also mentions contracts, so select the named result explicitly.
  await palette.getByRole("button", { name: /Contract Edit mappings/ }).click();
  await page.getByLabel("Pipeline name").waitFor();
  ok("Navigation: moving between authoring pages retains dirty edits",
    await page.getByLabel("Pipeline name").inputValue() === "keyboard-draft"
    && await page.getByText("Unsaved changes", { exact: false }).isVisible());
  await go("Pipelines");
  page.once("dialog", (d) => d.dismiss());
  await page.getByRole("button", { name: "New pipeline", exact: true }).click();
  await go("Sources");
  ok("Navigation: cancelling draft replacement retains the draft", await page.getByLabel("Pipeline name").inputValue() === "keyboard-draft");
  await go("Pipelines");
  page.once("dialog", (d) => d.accept());
  await page.getByRole("button", { name: "New pipeline", exact: true }).click();
  ok("Navigation: confirmed replacement starts unnamed", await page.getByLabel("Pipeline name").inputValue() === "");

  if (fixture) {
    // --- Real production components, controlled proposals ------------------
    await page.getByLabel("Pipeline name").fill("fixture-review");
    await page.locator(".form-grid select").first().selectOption("csv");
    await page.getByPlaceholder("/data/customers.csv").fill("/fixture/source.csv");
    await page.getByRole("button", { name: "Read schema", exact: true }).click();
    await page.getByRole("button", { name: "Run classification", exact: true }).click();
    await page.getByLabel("accept email", { exact: true }).waitFor();
    ok("Classify: proposals are never autoaccepted", await page.locator(".classification-review input[type=checkbox]:checked").count() === 0);
    ok("Classify: full attention and quiet counts are shown", await shown("2 need attention · 3 quiet"));
    ok("Classify: unlicensed PCI warning remains visible", await shown("not") && await page.locator(".downgrade").isVisible());

    // --- Bulk accept: what it sweeps up, and what it must not --------------
    // The fixture is built for this. email is pii, agreed by value and by
    // name, with mask proposed — the case a reviewer would only be rubber
    // stamping. card_number is pci with no licensed vault, so it is a
    // downgrade somebody has to accept by name; if a bulk button can tick it,
    // the acknowledgement flow is decorative.
    const bulk = page.locator(".bulk-bar");
    const acceptUncontested = page.getByTestId("bulk-accept");
    ok("Bulk: the uncontested set is one column of five", (await bulk.textContent()).includes("1 uncontested of 5 columns"));
    await page.getByLabel("Search classification columns").fill("card_number");
    ok("Bulk: filtering the view does not change the population",
      (await bulk.textContent()).includes("1 uncontested of 5 columns"));
    await page.getByLabel("Search classification columns").fill("");
    await acceptUncontested.click();
    ok("Bulk: the uncontested column is accepted", await page.getByLabel("accept email", { exact: true }).isChecked());
    ok("Bulk: an unlicensed PCI downgrade is never swept up",
      !(await page.getByLabel("accept card_number", { exact: true }).isChecked())
      && await page.locator(".downgrade").isVisible());
    ok("Bulk: the set empties once it is accepted", (await bulk.textContent()).includes("0 uncontested of 5 columns"));
    ok("Bulk: accepting does not change the proposed protection",
      await page.getByLabel("Protection for email").inputValue() === "mask");
    await page.getByRole("button", { name: /^Clear all \d+ acceptances$/ }).click();
    ok("Bulk: one press undoes it", await page.locator(".classification-review input[type=checkbox]:checked").count() === 0
      && (await bulk.textContent()).includes("1 uncontested of 5 columns"));

    // The rule the fixture above cannot tell apart. Unlicensed, card_number is
    // excluded because it is a downgrade — so a predicate that had lost its
    // "pci is never uncontested" clause would still pass everything above.
    // With a licensed vault it is neither a downgrade nor unprotected, and the
    // class rule is the only thing left holding the line. This is the case
    // that proves the sentence on the screen.
    await page.route("**/v1/licence", (route) => route.fulfill({
      contentType: "application/json",
      body: JSON.stringify({ licensed: true, vault_configured: true,
        vault_uri: "https://vault.invalid", detail: "Test fixture: licensed vault",
        vault_uri_env: "VAULT_URI", licence_env: "LICENCE" }),
    }));
    await page.reload({ waitUntil: "networkidle" });
    await go("Sources");
    await page.getByLabel("Pipeline name").fill("fixture-licensed");
    await page.locator(".form-grid select").first().selectOption("csv");
    await page.getByPlaceholder("/data/customers.csv").fill("/fixture/source.csv");
    await page.getByRole("button", { name: "Read schema", exact: true }).click();
    await go("Classify");
    await page.getByRole("button", { name: "Run classification", exact: true }).click();
    await page.getByLabel("accept email", { exact: true }).waitFor();
    ok("Bulk: a licensed vault removes the downgrade", await page.locator(".downgrade").count() === 0);
    ok("Bulk: PCI stays out of the set even when it is fully protected",
      (await page.locator(".bulk-bar").textContent()).includes("1 uncontested of 5 columns"));
    await page.getByTestId("bulk-accept").click();
    ok("Bulk: a licensed PCI column is still left for a person",
      !(await page.getByLabel("accept card_number", { exact: true }).isChecked())
      && await page.getByLabel("accept email", { exact: true }).isChecked());
    await page.unroute("**/v1/licence");
    await page.reload({ waitUntil: "networkidle" });

    // Back to the unlicensed fixture the checks below are written against.
    await go("Sources");
    await page.getByLabel("Pipeline name").fill("fixture-review");
    await page.locator(".form-grid select").first().selectOption("csv");
    await page.getByPlaceholder("/data/customers.csv").fill("/fixture/source.csv");
    await page.getByRole("button", { name: "Read schema", exact: true }).click();
    await go("Classify");
    await page.getByRole("button", { name: "Run classification", exact: true }).click();
    await page.getByLabel("accept email", { exact: true }).waitFor();
    const filter = page.getByLabel("Filter by review status");
    const columnSearch = page.getByLabel("Search classification columns");
    await columnSearch.fill("email");
    ok("Classify: text search matches a column", await page.getByLabel("accept email", { exact: true }).isVisible()
      && await page.getByLabel("accept card_number", { exact: true }).count() === 0);
    await page.getByLabel("accept email", { exact: true }).check();
    await columnSearch.fill("");
    await filter.selectOption("accepted");
    ok("Classify: accepted filter reflects an explicit decision", await page.getByLabel("accept email", { exact: true }).isChecked()
      && await page.getByLabel("accept card_number", { exact: true }).count() === 0);
    await filter.selectOption("pending");
    ok("Classify: awaiting review excludes accepted decisions", await page.getByLabel("accept email", { exact: true }).count() === 0
      && await page.getByLabel("accept card_number", { exact: true }).isVisible());
    await filter.selectOption("quiet");
    await columnSearch.fill("record_id");
    await page.getByRole("button", { name: "Review the remaining 3" }).click();
    ok("Classify: filtered folded rows keep source positions", (await page.locator("#folded-columns tbody tr").first().textContent()).trim().startsWith("3record_id"));
    ok("Classify: filters never shrink the review population", await shown("Showing 1 of 3 folded columns")
      && await page.getByLabel("sign for the 3 folded columns").count() === 0);
    await go("Contract");
    await page.getByRole("button", { name: "Validate and save", exact: true }).click();
    ok("Classify: filtering cannot bypass the folded review gate", await page.getByRole("alert").filter({ hasText: "3 columns are folded away" }).isVisible());
    await go("Classify");
    await page.getByRole("button", { name: "Review the remaining 3" }).click();
    await page.getByLabel("sign for the 3 folded columns").fill("Fixture reviewer");
    await page.getByRole("button", { name: "Reviewed: none of these 3 needs classifying" }).click();
    ok("Classify: the explicit signature records the full count", await shown("3 folded columns reviewed by"));
    await page.getByLabel("Filter by review status").selectOption("quiet");
    ok("Classify: switching filters preserves the signature", await shown("3 folded columns reviewed by"));
    await page.getByLabel("Search classification columns").fill("region_code");
    await page.locator("#folded-columns").getByRole("button", { name: "classify by hand" }).click();
    ok("Classify: a manual declaration invalidates a changed folded count", await shown("2 columns are folded away.")
      && !(await shown("2 folded columns reviewed by")));
    await page.getByRole("button", { name: "Clear filters", exact: true }).click();
    ok("Classify: a manual declaration is not accepted", !(await page.getByLabel("accept region_code", { exact: true }).isChecked()));

    // Snapshot race: hold one response while the author keeps typing.
    let releaseSave;
    const pendingSave = new Promise((resolve) => { releaseSave = resolve; });
    let startedSave;
    const started = new Promise((resolve) => { startedSave = resolve; });
    const saveRoute = "**/v1/drafts/fixture-review";
    await page.route(saveRoute, async (route) => {
      const r = route.request();
      if (r.method() !== "PUT") return route.fallback();
      const response = fixture.handle(r.url(), r.method(), r.postDataJSON());
      startedSave();
      await pendingSave;
      await route.fulfill({ status: response.status, contentType: "application/json", body: JSON.stringify(response.body) });
    });
    const savesBefore = fixture.requests.filter((r) => r.method === "PUT" && r.pathname.includes("/drafts/")).length;
    await page.keyboard.press("Control+s");
    await started;
    await page.keyboard.press("Control+s");
    await page.getByLabel("Pipeline name").fill("fixture-review-newer");
    releaseSave();
    await page.getByRole("alert").filter({ hasText: "earlier snapshot" }).waitFor();
    ok("Save: edits made during a pending response survive", await page.getByLabel("Pipeline name").inputValue() === "fixture-review-newer"
      && await page.getByText("Unsaved changes", { exact: false }).isVisible());
    ok("Save: repeated shortcut does not start concurrent saves", fixture.requests.filter((r) => r.method === "PUT" && r.pathname.includes("/drafts/")).length === savesBefore + 1);
    await page.unroute(saveRoute);
    await page.keyboard.press("Meta+s");
    await page.waitForFunction(() => document.querySelector(".draft-state")?.textContent.includes("Progress saved"));
    ok("Save: Cmd+S saves progress, not a contract", fixture.drafts.has("fixture-review-newer"));
    ok("Keyboard: no publish, write or delete requests were made", fixture.requests.every((r) => !/\/publish$|\/write$/.test(r.pathname) && r.method !== "DELETE"));

    // Loading/error/empty states must not invent operational data.
    await page.route("**/v1/drafts", (route) => route.fulfill({ status: 503, contentType: "application/json", body: JSON.stringify({ detail: "Fixture unavailable" }) }));
    await page.reload({ waitUntil: "networkidle" });
    ok("Pipelines: failed fetch is not reported as an empty account", await heading("Drafts couldn’t be loaded")
      && await page.getByRole("button", { name: "Create your first pipeline" }).count() === 0);
    await page.unroute("**/v1/drafts");
    await page.route("**/v1/drafts", (route) => route.fulfill({ contentType: "application/json", body: "[]" }));
    await page.reload({ waitUntil: "networkidle" });
    ok("Pipelines: true empty state offers a useful starting point", await page.getByRole("button", { name: "Create your first pipeline" }).isVisible());
    await page.screenshot({ path: path.join(SHOTS, "empty.png"), fullPage: true });
    await page.unroute("**/v1/drafts");
  }
  await page.emulateMedia({ reducedMotion: "reduce" });
  await page.reload({ waitUntil: "networkidle" });
  ok("Accessibility: reduced motion disables page animation", await page.locator(".page-stack").evaluate((el) => getComputedStyle(el).animationName === "none"));
  await page.setViewportSize({ width: 390, height: 844 });
  await page.screenshot({ path: path.join(SHOTS, "mobile.png"), fullPage: true });
  await page.getByRole("button", { name: "Search pages (Cmd or Ctrl K)" }).click();
  ok("Palette: dialog fits a 390px viewport", await palette.evaluate((el) => el.getBoundingClientRect().width <= 390));
  await page.keyboard.press("Escape");

  // ── the author's view ───────────────────────────────────────────────────
  //
  // Settings belong to the admin group; everyone else authors pipelines. The
  // server enforces that whatever the browser believes, so what is checked
  // here is only that an author is not offered a control that is going to be
  // refused — and, just as important, that they are still offered the whole
  // of their own job.
  {
    await page.setViewportSize({ width: 1280, height: 900 });
    await page.route("**/v1/auth/me", (route) => route.fulfill({
      contentType: "application/json",
      body: JSON.stringify({ user: "author-user", admin: false,
                             auth_mode: "basic", admin_group_configured: true }),
    }));
    await page.reload({ waitUntil: "networkidle" });

    await page.getByRole("button", { name: /Sources/ }).first().click();
    await page.waitForTimeout(200);
    ok("Author: no New connection button",
      !(await page.getByRole("button", { name: "New connection" })
        .isVisible().catch(() => false)));
    ok("Author: told who manages connections",
      await page.getByText("Connections are managed by an administrator")
        .isVisible().catch(() => false));

    await page.getByRole("button", { name: /Git remote/ }).first().click();
    await page.waitForTimeout(200);
    ok("Author: no Save remote button",
      !(await page.getByRole("button", { name: "Save remote" })
        .isVisible().catch(() => false)));
    ok("Author: still sees where publishes go",
      await page.getByText("An administrator sets the git remote")
        .isVisible().catch(() => false));
    await page.screenshot({ path: path.join(SHOTS, "author.png"), fullPage: true });

    // The half that a hide-everything implementation would fail.
    await page.getByRole("button", { name: /Pipelines/ }).first().click();
    await page.waitForTimeout(200);
    ok("Author: can still open the pipelines they author",
      (await page.locator("tbody tr").count()) > 0);

    await page.unroute("**/v1/auth/me");
    await page.reload({ waitUntil: "networkidle" });
    await page.getByRole("button", { name: /Sources/ }).first().click();
    await page.waitForTimeout(200);
    ok("Admin: the connection control comes back",
      await page.getByRole("button", { name: "New connection" })
        .isVisible().catch(() => false));
  }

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
