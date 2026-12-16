"""Author one artio-etl pipeline in the editor, in a real browser, and photograph
every step.

    python3 etl-journey.py <pipeline.json> <shots dir> [--editor http://127.0.0.1:5175/]

The pipeline JSON says what a person would build: the blocks, their columns
and filters, the joins with their grouping, the target loads, the run
parameters. The script clicks it in — Add source, the inspector, Add join,
Group and aggregate, Add target load — and presses Save. What lands on disk
is what the editor sent to the control plane and artio-etl validated: the
document the editor holds, not this file.
"""
import json
import os
import sys
import time
from playwright.sync_api import sync_playwright

def _port(name, default):
    # A host port as ports.sh recorded it (.state/ports.env), unless this
    # shell says otherwise.
    if os.environ.get(name):
        return os.environ[name]
    kept = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), ".state", "ports.env")
    if os.path.exists(kept):
        for line in open(kept):
            if line.startswith(name + "="):
                return line.split("=", 1)[1].strip()
    return default


EDITOR = "http://127.0.0.1:" + _port("ARTIO_ETL_UI_PORT", "5175") + "/"


def main():
    spec = json.load(open(sys.argv[1]))
    shots = sys.argv[2]
    extra = [a for a in sys.argv[3:] if not a.startswith("--")]
    editor = extra[0] if extra else EDITOR
    editing = "--edit" in sys.argv
    os.makedirs(shots, exist_ok=True)
    pl = spec["pipeline"]
    name = pl["name"]
    n = [0]

    def shot(pg, what):
        n[0] += 1
        path = os.path.join(shots, f"{n[0]:02d}-{what}.png")
        pg.screenshot(path=path, full_page=True)
        print(f"[{name}] {path}")

    def field(pg, label, kind="input", last=True):
        """The control beside a label in the inspector: input, select or textarea."""
        labels = label if isinstance(label, (list, tuple)) else [label]
        for lab in labels:
            rows = pg.locator(f'.field-row:has(label:text-is("{lab}"))')
            if rows.count():
                row = rows.last if last else rows.first
                return row.locator(kind).first
        have = [t.strip() for t in pg.locator(".field-row label").all_inner_texts()]
        raise RuntimeError(f"no field labelled {labels}; the inspector has {have}")

    def set_text(pg, label, value, last=True):
        el = field(pg, label, "input, textarea", last)
        el.fill(str(value)); pg.keyboard.press("Tab"); pg.wait_for_timeout(150)

    def set_select(pg, label, value, last=True):
        field(pg, label, "select", last).select_option(str(value)); pg.wait_for_timeout(250)

    with sync_playwright() as p:
        b = p.chromium.launch(
            # Headless on Linux (WSL included) with no GPU: without these the
            # page never settles and every click or screenshot waits it out,
            # as onboard-journey.mjs found first. Nothing drawn here needs one.
            args=["--disable-gpu", "--disable-software-rasterizer"] if sys.platform.startswith("linux") else [])
        pg = b.new_page(viewport={"width": 1440, "height": 1000})
        pg.goto(editor); pg.wait_for_timeout(1500)
        pg.get_by_role("button", name="Pipelines").first.click(); pg.wait_for_timeout(600)
        if editing:
            # Open the saved pipeline in the picker — the editor then holds the
            # commit it was opened at, and a save is a change to that, not a
            # second pipeline of the same name — and re-point every block and
            # target at the catalog the JSON names. The rest of the document
            # is left as the editor has it: the diff on disk is the catalog.
            pick = pg.locator("select", has=pg.locator("option", has_text=name)).first
            pick.select_option(label=name); pg.wait_for_timeout(1200)
            shot(pg, "opened-existing")
            for blk in pl["blocks"]:
                cat = blk["source"].get("catalog")
                if not cat:
                    continue
                node = pg.locator(".react-flow__node", has_text=blk["name"]).first
                node.evaluate("el => el.scrollIntoView({block: 'center', inline: 'center'})"); pg.wait_for_timeout(300)
                node.locator(".node-name").first.click(force=True); pg.wait_for_timeout(400)
                # The source's catalog is the first such field in the inspector;
                # the target's, when the same node writes, is the last.
                set_text(pg, ["Catalog", "Connection"], cat, last=False)
                shot(pg, f"block-{blk['name']}-catalog")
            for t in pl.get("targets", []):
                if not t.get("catalog"):
                    continue
                node = pg.locator(".react-flow__node", has_text=t["block"]).first
                node.evaluate("el => el.scrollIntoView({block: 'center', inline: 'center'})"); pg.wait_for_timeout(300)
                node.locator(".node-name").first.click(force=True); pg.wait_for_timeout(400)
                set_text(pg, "Catalog", t["catalog"])
                shot(pg, f"target-{t['table'].replace('.', '-')}-catalog")
            pl = {"name": name, "blocks": [], "joins": [], "targets": []}
        else:
            pg.get_by_role("button", name="New").click(); pg.wait_for_timeout(600)

        if not editing:
            # ---- the pipeline itself: name, description, run parameters
            set_text(pg, "Name", name)
            set_text(pg, "Description", pl.get("description", ""))
            if pl.get("parameters"):
                set_text(pg, "Parameters", "\n".join(f"{x['name']}: {x.get('type','string')}" for x in pl["parameters"]))
            shot(pg, "new-pipeline")

            # ---- blocks: sources with their columns and filters
        for blk in pl["blocks"]:
            pg.get_by_role("button", name="+ Add source").click(); pg.wait_for_timeout(500)
            pg.get_by_label("Dataframe name").fill(blk["name"]); pg.wait_for_timeout(200)
            src = blk["source"]
            set_select(pg, "Kind", src["kind"])
            if src.get("catalog"):
                set_text(pg, ["Catalog", "Connection"], src["catalog"])
            elif src.get("connection"):
                set_text(pg, ["Connection"], src["connection"])
            if src.get("table"):
                set_text(pg, "Table", src["table"])
            if blk.get("filters"):
                set_text(pg, "Filters", "\n".join(blk["filters"]))
            for col in blk.get("columns", []):
                pg.get_by_role("button", name="+ Add column").click(); pg.wait_for_timeout(200)
                # The keep checkbox is labelled with the column's own name, so the
                # row is found by its checkbox, not by a label that changes.
                row = pg.locator("tr").filter(has=pg.locator("input.check[type=checkbox]")).last
                texts = row.locator("input[type=text]")
                # Each cell commits on blur: Tab out of it.
                texts.nth(0).fill(col["name"]); pg.keyboard.press("Tab")
                if texts.count() > 1:
                    texts.nth(1).fill(col.get("type", "string")); pg.keyboard.press("Tab")
                if col.get("alias"):
                    alias = row.get_by_placeholder("—")
                    if alias.count():
                        alias.fill(col["alias"]); pg.keyboard.press("Tab")
                keep = row.locator("input.check[type=checkbox]").first
                if keep.count() and keep.is_checked() != bool(col.get("keep", True)):
                    keep.click()
                pg.wait_for_timeout(120)
            shot(pg, f"block-{blk['name']}")

        # ---- joins
        for j in pl.get("joins", []):
            if j.get("type") == "passthrough":
                pg.get_by_role("button", name="+ Add passthrough").click(); pg.wait_for_timeout(500)
            else:
                pg.get_by_role("button", name="+ Add join").click(); pg.wait_for_timeout(500)
            pg.get_by_label("Dataframe name").fill(j["name"]); pg.wait_for_timeout(200)
            if j.get("type") and j["type"] != "passthrough":
                set_select(pg, "Type", j["type"])
            if j.get("left"):
                set_select(pg, "Input" if j.get("type") == "passthrough" else "Left", j["left"])
            if j.get("right"):
                set_select(pg, "Right", j["right"])
            if j.get("using"):
                set_text(pg, "Using", ", ".join(j["using"]))
            if j.get("filters"):
                set_text(pg, "Filters", "\n".join(j["filters"]))
            if j.get("groupBy") or j.get("aggregates"):
                if pg.get_by_role("button", name="Group and aggregate").count():
                    pg.get_by_role("button", name="Group and aggregate").click(); pg.wait_for_timeout(400)
                if j.get("groupBy"):
                    set_text(pg, "Group by", ", ".join(j["groupBy"]))
                for i, a in enumerate(j.get("aggregates", [])):
                    if i > 0:
                        pg.get_by_role("button", name="Add aggregate").click(); pg.wait_for_timeout(200)
                    # An aggregate row: the function, the column it owns (offered
                    # from the input's columns), and the output name.
                    row = pg.locator(".field-row:has(div.inline select)").nth(i)
                    row.locator("select").nth(0).select_option(a["fn"]); pg.wait_for_timeout(150)
                    row.locator("select").nth(1).select_option(a["column"]); pg.wait_for_timeout(150)
                    if a.get("alias"):
                        # The output-name cell's placeholder is the default name
                        # (fn_column) once the column is chosen; take the cell itself.
                        row.locator("input[type=text]").last.fill(a["alias"]); pg.keyboard.press("Tab")
                    pg.wait_for_timeout(120)
                if j.get("having"):
                    set_text(pg, "Having", "\n".join(j["having"]))
            shot(pg, f"join-{j['name']}")

        # ---- targets: select the node that writes, add a target load
        for t in pl.get("targets", []):
            current = pg.get_by_label("Dataframe name")
            if not (current.count() and current.input_value() == t["block"]):
                node = pg.locator(".react-flow__node", has_text=t["block"]).first
                node.evaluate("el => el.scrollIntoView({block: 'center', inline: 'center'})")
                pg.wait_for_timeout(300)
                node.locator(".node-name").first.click(force=True); pg.wait_for_timeout(400)
            pg.get_by_role("button", name="+ Add target load").click(); pg.wait_for_timeout(500)
            load = t.get("load", {})
            set_select(pg, "Mode", load.get("mode", "append"))
            if t.get("format"):
                set_select(pg, "Format", t["format"])
            if t.get("catalog"):
                set_text(pg, "Catalog", t["catalog"])
            set_text(pg, "Table", t["table"])
            if load.get("overwriteFilter"):
                set_text(pg, "Overwrite filter", load["overwriteFilter"])
            if load.get("keys"):
                set_text(pg, "Keys", ", ".join(load["keys"]))
            if load.get("trackedColumns"):
                set_text(pg, "Tracked", ", ".join(load["trackedColumns"]))
            for lab, key in (("Effective from", "effectiveFrom"), ("Effective to", "effectiveTo"),
                             ("Current flag", "currentFlag"), ("Deleted flag", "deletedFlag")):
                if load.get(key):
                    set_text(pg, lab, load[key])
            if load.get("deletes"):
                by = {"operation": "an operation code", "absence": "absence from a full snapshot", "none": "this source never deletes"}[load["deletes"]["detectedBy"]]
                set_select(pg, "Deletes arrive by", by)
                if load["deletes"].get("snapshotAtParameter"):
                    set_text(pg, "Snapshot-at parameter", load["deletes"]["snapshotAtParameter"])
            shot(pg, f"target-{t['table'].replace('.', '-')}")

        # ---- save: the editor sends its document to the control plane
        status = pg.locator("body").inner_text()
        k = status.find("dataframes")
        print(f"[{name}] before save:", status[max(0, k - 40):k + 260].replace("\n", " | "))
        # Deselect: the pipeline section and its problems show when nothing is selected.
        pg.locator(".react-flow__pane").first.click(position={"x": 5, "y": 5}, force=True); pg.wait_for_timeout(500)
        status = pg.locator("body").inner_text()
        open(os.path.join(shots, "status-before-save.txt"), "w").write(status)
        probs = [t.strip() for t in pg.locator(".problem").all_inner_texts()]
        if not probs and "problem" in status:
            pg.keyboard.press("Escape"); pg.wait_for_timeout(400)
            probs = [t.strip() for t in pg.locator(".problem").all_inner_texts()]
        if probs:
            print(f"[{name}] problems:", " || ".join(x.replace("\n", " ")[:220] for x in probs))
            shot(pg, "problems")
        save = pg.get_by_role("button", name="Save as new")
        if save.count() == 0:
            save = pg.get_by_role("button", name="Save")
        save.first.click()
        for _ in range(60):
            pg.wait_for_timeout(1000)
            t = pg.locator("body").inner_text()
            if "Saved" in t or "saved" in t or "409" in t or "invalid" in t.lower():
                break
        pg.wait_for_timeout(800)
        shot(pg, "saved")
        body = pg.locator("body").inner_text()
        i = body.lower().find("saved")
        print(f"[{name}] result:", body[max(0, i - 80):i + 120].replace("\n", " | ") if i >= 0 else body[-300:].replace("\n", " | "))
        b.close()


if __name__ == "__main__":
    main()
