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

const BASE = process.argv[2] ?? "http://localhost:5199";
const SHOTS = path.join(os.tmpdir(), "snook-ui-check");

let pass = 0, fail = 0;
const ok = (label, cond, detail = "") => {
  console.log(`${cond ? "  ok  " : "  FAIL"}  ${label}${detail ? "  -> " + detail : ""}`);
  cond ? pass++ : fail++;
};

const ENGINE = process.env.BROWSER === "webkit" ? webkit : chromium;
const browser = await ENGINE.launch();
console.log(`  engine: ${process.env.BROWSER === "webkit" ? "webkit" : "chromium"}`);
const page = await browser.newPage({ viewport: { width: 1440, height: 1000 } });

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
  for (const w of [1440, 1100, 900, 700]) {
    await page.setViewportSize({ width: w, height: 1000 });
    await page.reload({ waitUntil: "networkidle" });
    for (const nav of ["Pipelines", "Sources", "Classify", "Contract"]) {
      await page.locator(".nav-item", { hasText: nav }).first().click();
      await page.waitForTimeout(280);
      const over = await page.evaluate(() =>
        document.documentElement.scrollWidth - document.documentElement.clientWidth);
      ok(`${nav} at ${w}px: no sideways scroll`, over <= 2, `${over}px`);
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
  ok("Rail: the mark carries the name and nothing else", brand === "Snook",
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
    await page.getByRole("heading", { name: /About Snook/ }).isVisible());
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
    await page.getByRole("heading", { name: "Help" }).isVisible());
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
    await page.getByRole("heading", { name: "Git remote" }).isVisible());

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
  // --- The rail's two settings ---------------------------------------------
  // A link said "Dark theme" whether or not you were in one. A switch shows
  // which way it is set without reading the label to work it out.
  const themeSwitch = page.getByRole("switch", { name: "Dark theme" });
  ok("Rail: the theme is a switch", await themeSwitch.isVisible());
  ok("Rail: and it shows which way it is set",
    (await themeSwitch.getAttribute("aria-checked")) === "false");
  ok("Rail: field notes is a switch too",
    await page.getByRole("switch", { name: "Field notes" }).isVisible());

  // Drawn, not spelled — and the words survive where they cost nothing.
  const toggles = await page.locator(".rail-settings .icon-toggle")
    .evaluateAll((bs) => bs.map((b) => ({
      words: (b.textContent ?? "").trim(),
      drawn: !!b.querySelector("svg"),
      title: b.getAttribute("title") ?? "",
      name: b.getAttribute("aria-label") ?? "",
    })));
  ok("Rail: both toggles are an icon and no words", toggles.length === 2
    && toggles.every((t) => t.drawn && t.words === ""),
    toggles.map((t) => t.words || "(icon)").join(", "));
  ok("Rail: and each still says what it is on hover",
    toggles.every((t) => t.title && t.name), toggles.map((t) => t.title).join(", "));
  ok("Rail: the moon offers the dark theme while the page is light",
    /Dark theme/.test(toggles[0].title), toggles[0].title);
  ok("Rail: the foot carries only the two pages you read",
    (await page.locator(".rail-footer button").allTextContents())
      .join("|") === "Help|About");
  ok("Rail: and they are centred under it",
    (await page.locator(".rail-footer")
      .evaluate((el) => getComputedStyle(el).justifyContent)) === "center");

  await themeSwitch.click();
  await page.waitForTimeout(400);
  const dark = await ground();
  ok("the theme toggle changes the page ground", light !== dark, `${light} both`);
  ok("and the switch now reads as on",
    (await themeSwitch.getAttribute("aria-checked")) === "true");
  // In the dark it offers the way back, which is the whole point of the pair.
  ok("and the icon now offers the way back",
    /Light theme/.test((await themeSwitch.getAttribute("title")) ?? ""));
  await page.screenshot({ path: path.join(SHOTS, "dark.png"), fullPage: true });
  await themeSwitch.click();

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
