/* Reads the palette out of tokens.css and checks it against WCAG.
 *
 *   node scripts/contrast-check.mjs
 *
 * A colour choice is the kind of thing that is checked once, by eye, on the
 * machine of whoever chose it — and then a later edit moves a value two shades
 * and nobody re-checks. The screen that suffers is the densest one, which here
 * is Classify: a table of per-column decisions where the secondary text is the
 * evidence somebody is reading to decide whether a column holds card data.
 *
 * So this is a gate rather than a note. It parses the CSS rather than
 * duplicating the values, because a copy is a thing that drifts.
 *
 * The thresholds are WCAG 2.2 AA: 4.5:1 for body text, 3:1 for UI components
 * and graphics. Decorative separators are exempt and are listed as such —
 * --hairline is meant to be barely there, and holding it to 3:1 would make it
 * a line instead of a whisper.
 */
import fs from "node:fs";
import path from "node:path";

const HERE = path.dirname(new URL(import.meta.url).pathname);
const CSS = fs.readFileSync(path.join(HERE, "..", "src", "styles", "tokens.css"), "utf8");

/** Pull one theme's custom properties out of the stylesheet. */
function theme(selector) {
  const block = CSS.split(selector)[1]?.split("}")[0];
  if (!block) throw new Error(`contrast-check: no ${selector} block in tokens.css`);
  const out = {};
  for (const [, name, value] of block.matchAll(/--([\w-]+):\s*([^;]+);/g)) {
    out[name] = value.trim();
  }
  return out;
}

const srgb = (hex) => {
  const h = hex.replace("#", "");
  if (!/^[0-9a-f]{6}$/i.test(h)) return null;
  return [0, 2, 4].map((i) => parseInt(h.slice(i, i + 2), 16) / 255);
};
const luminance = (rgb) => {
  const [r, g, b] = rgb.map((u) =>
    u <= 0.04045 ? u / 12.92 : Math.pow((u + 0.055) / 1.055, 2.4));
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
};
const ratio = (a, b) => {
  const [x, y] = [luminance(a), luminance(b)];
  const [hi, lo] = x > y ? [x, y] : [y, x];
  return (hi + 0.05) / (lo + 0.05);
};

// What each pair is FOR, because the threshold follows the purpose. A colour
// used as text needs 4.5; the same colour drawing a box needs 3.
const PAIRS = [
  ["text", "surface", 4.5, "body text"],
  ["text-secondary", "surface", 4.5, "secondary text — every evidence cell in Classify"],
  ["text-tertiary", "surface", 4.5, "tertiary text"],
  ["text", "canvas", 4.5, "body text on the page ground"],
  ["text-secondary", "canvas", 4.5, "secondary text on the page ground"],
  ["accent", "surface", 4.5, "accent as a link or an active item"],
  ["success", "surface", 4.5, "success text"],
  ["warning", "surface", 4.5, "warning text"],
  ["error", "surface", 4.5, "error text"],
  ["control-border", "surface", 3.0, "input outline and table rule (WCAG 1.4.11)"],
  ["accent-ink", "accent", 4.5, "label on an accent button"],
];

// Deliberately not checked, and named so the omission is a decision rather
// than an oversight: --hairline separates without informing. If it ever
// carries meaning it belongs in PAIRS and needs a different value.
const DECORATIVE = ["hairline"];

let failed = 0;
for (const [selector, label] of [[":root", "light"], ['[data-theme="dark"]', "dark"]]) {
  const t = theme(selector);
  // The dark block only overrides; anything it does not name is inherited.
  const base = label === "dark" ? { ...theme(":root"), ...t } : t;
  console.log(`\n  ${label}`);
  for (const [fg, bg, need, what] of PAIRS) {
    const a = srgb(base[fg]);
    const b = srgb(base[bg]);
    if (!a || !b) {
      console.log(`    SKIP  ${what} (--${fg} or --${bg} is not a hex colour)`);
      continue;
    }
    const r = ratio(a, b);
    const ok = r >= need;
    if (!ok) failed++;
    console.log(`    ${ok ? "ok  " : "FAIL"}  ${r.toFixed(2)}:1  (needs ${need})  ${what}`);
  }
}
console.log(`\n  not checked, decorative by intent: ${DECORATIVE.map((d) => "--" + d).join(", ")}`);
console.log(failed === 0
  ? "\n  the palette meets WCAG 2.2 AA where it carries meaning\n"
  : `\n  ${failed} pair(s) below threshold\n`);
process.exit(failed === 0 ? 0 : 1);
