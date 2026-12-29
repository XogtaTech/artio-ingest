#!/usr/bin/env python3
"""Render the distribution guide to a PDF.

    ../../artio-ingest-api/.venv/bin/python dist/build.py [GUIDE.md] [dist/<name>.pdf]

Markdown in, one self-contained PDF out: the images under evidence/ are
resampled to print width and embedded, the page is laid out for A4 and
rendered by the headless Chromium the UI journeys already use. Nothing
else is required.
"""
import base64, html as H, os, re, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
# GUIDE.md itself, not a distribution copy of it. There were two tellings of
# the run for a while — this one and the repository's — and only one of them
# was kept up to date. Image paths resolve against ROOT either way, so the
# source can simply be the guide.
SRC = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "GUIDE.md")
OUT = sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, "protected-data-plane.pdf")
IMG_WIDTH = 1100  # px; the A4 text width at 150 dpi, as JPEG


def image_uri(path, cache):
    """A screenshot under evidence/, resampled for print, as a data URI."""
    dst = os.path.join(cache, path.replace("/", "_")[:-4] + ".jpg")
    if not os.path.exists(dst):
        subprocess.run(["sips", "-s", "format", "jpeg", "-s", "formatOptions", "80", "--resampleWidth", str(IMG_WIDTH),
                        path, "--out", dst], check=True, capture_output=True)
    return "data:image/jpeg;base64," + base64.b64encode(open(dst, "rb").read()).decode()


def inline(t):
    t = H.escape(t, quote=False)
    t = re.sub(r"`([^`]+)`", lambda m: "<code>" + m.group(1) + "</code>", t)
    t = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", t)
    t = re.sub(r"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?![\w*])", r"<em>\1</em>", t)
    return t


def render(md, imgs):
    lines = md.split("\n"); out = []; i = 0; para = []; title = ""
    def flush():
        nonlocal para
        if para: out.append("<p>" + inline(" ".join(para)) + "</p>"); para = []
    while i < len(lines):
        l = lines[i]
        if l.startswith("```"):
            flush(); j = i + 1; buf = []
            while j < len(lines) and not lines[j].startswith("```"): buf.append(lines[j]); j += 1
            out.append("<pre>" + H.escape("\n".join(buf)) + "</pre>"); i = j + 1; continue
        if l.startswith("    ") and not para:
            flush(); buf = []
            while i < len(lines) and (lines[i].startswith("    ") or lines[i].strip() == ""):
                if lines[i].strip() == "" and (i + 1 >= len(lines) or not lines[i + 1].startswith("    ")): break
                buf.append(lines[i][4:]); i += 1
            out.append("<pre>" + H.escape("\n".join(buf).rstrip()) + "</pre>"); continue
        m = re.match(r"^(#{1,3}) (.*)", l)
        if m:
            flush(); lvl = len(m.group(1)); txt = m.group(2)
            if lvl == 1: title = txt; i += 1; continue
            out.append("<h%d>%s</h%d>" % (lvl, inline(txt), lvl)); i += 1; continue
        m = re.match(r"^!\[([^\]]*)\]\(([^)]+)\)", l.strip())
        if m:
            flush()
            out.append('<figure><img src="%s" alt="%s"><figcaption>%s</figcaption></figure>'
                       % (imgs[m.group(2)], H.escape(m.group(1)), inline(m.group(1)))); i += 1; continue
        if l.startswith("|"):
            flush(); rows = []
            while i < len(lines) and lines[i].startswith("|"): rows.append(lines[i]); i += 1
            cells = lambda r: [c.strip() for c in r.strip().strip("|").split("|")]
            head = cells(rows[0]); body = [cells(r) for r in rows[2:]]
            t = "<table><thead><tr>" + "".join("<th>" + inline(c) + "</th>" for c in head) + "</tr></thead><tbody>"
            for r in body: t += "<tr>" + "".join("<td>" + inline(c) + "</td>" for c in r) + "</tr>"
            out.append(t + "</tbody></table>"); continue
        if re.match(r"^\s*\d+\. ", l):
            flush(); items = []
            while i < len(lines) and (re.match(r"^\s*\d+\. ", lines[i]) or (lines[i].startswith("   ") and lines[i].strip())):
                if re.match(r"^\s*\d+\. ", lines[i]): items.append(re.sub(r"^\s*\d+\. ", "", lines[i]))
                else: items[-1] += " " + lines[i].strip()
                i += 1
            out.append("<ol>" + "".join("<li>" + inline(x) + "</li>" for x in items) + "</ol>"); continue
        if re.match(r"^\s*[-*] ", l):
            flush(); items = []
            while i < len(lines) and (re.match(r"^\s*[-*] ", lines[i]) or (lines[i].startswith("  ") and lines[i].strip())):
                if re.match(r"^\s*[-*] ", lines[i]): items.append(re.sub(r"^\s*[-*] ", "", lines[i]))
                else: items[-1] += " " + lines[i].strip()
                i += 1
            out.append("<ul>" + "".join("<li>" + inline(x) + "</li>" for x in items) + "</ul>"); continue
        if l.strip() == "": flush(); i += 1; continue
        para.append(l.strip()); i += 1
    flush()
    return title, "\n".join(out)


CSS = """
@page { size: A4; margin: 18mm 16mm 20mm 16mm; }
html { font-size: 10.5pt; }
body { margin: 0; color: #1B2733; font-family: "Source Sans 3", "Helvetica Neue", Arial, sans-serif; line-height: 1.5; }
.cover { height: 250mm; display: flex; flex-direction: column; justify-content: flex-end; page-break-after: always; border-left: 3pt solid #0F6E7C; padding-left: 10mm; }
.cover .eyebrow { font-family: "IBM Plex Mono", Menlo, monospace; font-size: 8.5pt; letter-spacing: .1em; text-transform: uppercase; color: #0F6E7C; margin: 0 0 6mm; }
.cover h1 { font-family: Fraunces, Georgia, serif; font-weight: 600; font-size: 30pt; line-height: 1.1; margin: 0 0 6mm; max-width: 20em; }
.cover p { font-size: 12pt; color: #4C5A67; max-width: 34em; margin: 0 0 3mm; }
.cover .who { font-family: "IBM Plex Mono", Menlo, monospace; font-size: 8.5pt; color: #7C8893; margin-top: 12mm; white-space: nowrap; }
h2 { font-family: Fraunces, Georgia, serif; font-weight: 600; font-size: 17pt; line-height: 1.2; margin: 0 0 4mm; padding-top: 3mm; border-top: 1pt solid #D7DEE3; page-break-before: always; page-break-after: avoid; }
body > h2:first-of-type { page-break-before: auto; border-top: none; padding-top: 0; margin-top: 6mm; }
h3 { font-family: Fraunces, Georgia, serif; font-weight: 500; font-size: 12.5pt; margin: 6mm 0 2mm; page-break-after: avoid; }
p { margin: 0 0 3mm; orphans: 3; widows: 3; }
p:has(+ pre) { page-break-after: avoid; }
strong { font-weight: 600; }
code { font-family: "IBM Plex Mono", Menlo, monospace; font-size: .88em; background: #EAF0F2; padding: 0 .25em; border-radius: 2pt; }
pre { font-family: "IBM Plex Mono", Menlo, monospace; font-size: 7.4pt; line-height: 1.45; background: #EAF0F2; border: .5pt solid #D7DEE3; border-radius: 3pt; padding: 3mm 4mm; margin: 0 0 4mm; white-space: pre-wrap; overflow-wrap: anywhere; page-break-inside: avoid; }
table { border-collapse: collapse; width: 100%; font-size: 8.5pt; margin: 0 0 4mm; page-break-inside: auto; font-variant-numeric: tabular-nums; }
th, td { text-align: left; padding: 1.4mm 2mm; border-bottom: .5pt solid #D7DEE3; vertical-align: top; }
th { font-family: "IBM Plex Mono", Menlo, monospace; font-weight: 500; font-size: 7pt; letter-spacing: .06em; text-transform: uppercase; color: #7C8893; background: #EAF0F2; }
tr { page-break-inside: avoid; }
figure { margin: 2mm 0 5mm; page-break-inside: avoid; }
figure img { display: block; max-width: 100%; max-height: 225mm; height: auto; border: .5pt solid #D7DEE3; border-radius: 3pt; }
figcaption { font-family: "IBM Plex Mono", Menlo, monospace; font-size: 7.5pt; color: #7C8893; margin-top: 1.5mm; }
ul { padding-left: 5mm; margin: 0 0 3mm; }
ol { padding-left: 6mm; margin: 0 0 4mm; }
ol li { margin: 0 0 2mm; }
"""


def lede(md):
    """The document's own opening paragraph, and the span of business days it
    covers.

    Both used to be written out here. The title came from the markdown and the
    paragraph under it did not, so a run could be re-titled — three days
    instead of eleven — and page one would still describe the old one. It did
    exactly that. Whatever the document says is what the cover says.
    """
    body = md.split("\n", 1)[1] if md.startswith("# ") else md
    para = []
    for line in body.split("\n"):
        if line.startswith("#"):
            break
        if not line.strip():
            if para:
                break
            continue
        para.append(line.strip())
    days = sorted(set(re.findall(r"\b(20\d\d-\d\d-\d\d)\b", md)))
    span = f"business days {days[0]} to {days[-1]}" if days else "platform demonstration"
    return " ".join(para), span


def main():
    md = open(SRC).read()
    cache = os.path.join(HERE, ".cache"); os.makedirs(cache, exist_ok=True)
    imgs = {}
    for f in sorted(set(re.findall(r"\]\((evidence/[^)]+\.png)\)", md))):
        p = os.path.join(ROOT, f)
        if not os.path.exists(p): sys.exit("missing image: " + f)
        imgs[f] = image_uri(p, cache)
    title, body = render(md, imgs)
    opening, span = lede(md)
    page = ("<!doctype html><html><head><meta charset='utf-8'><title>%s</title>"
            "<link rel='stylesheet' href='https://fonts.googleapis.com/css2?family=Fraunces:opsz,wght@9..144,500;9..144,600&family=Source+Sans+3:wght@400;600&family=IBM+Plex+Mono:wght@400;500&display=swap'>"
            "<style>%s</style></head><body>"
            "<section class='cover'><p class='eyebrow'>Artio Ingest · artio-etl · Artio Orchestra · Artio Custody · Artio Keyring</p><h1>%s</h1>"
            "<p>%s</p>"
            "<p class='who'>XogtaTech · platform demonstration · %s</p></section>%s"
            "</body></html>") % (H.escape(title), CSS, inline(title), inline(opening), H.escape(span), body)
    from playwright.sync_api import sync_playwright
    with sync_playwright() as p:
        b = p.chromium.launch(); pg = b.new_page()
        pg.set_content(page, wait_until="networkidle")
        pg.emulate_media(media="print")
        pg.pdf(path=OUT, format="A4", print_background=True, display_header_footer=True,
               header_template="<div></div>",
               footer_template="<div style='font-family:Menlo,monospace;font-size:7pt;color:#7C8893;width:100%%;padding:0 16mm;display:flex;justify-content:space-between'><span>%s</span><span class='pageNumber'></span></div>" % H.escape(title))
        b.close()
    print(OUT, round(os.path.getsize(OUT) / 1e6, 1), "MB;", len(imgs), "images")


if __name__ == "__main__":
    main()
