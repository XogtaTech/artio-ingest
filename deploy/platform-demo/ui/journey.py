"""Author one ingestion contract through the artio UI, in a real browser, and
photograph every step.

    python3 journey.py <pipeline.json> <shots dir> <contract out path> [--edit]

--edit opens the existing draft of the same name instead of starting one:
the source is re-read (a new copybook, a changed table), the classifier
runs again over the new columns, the decisions are applied, the schema
evolution the destination allows is set, and the contract is validated
and written again — the way a contract changes when its source does.

The pipeline file says what a person would type: the source, the
jurisdictions, the classification decisions (including columns the
classifier did not propose, declared by hand), and the destination. The
script clicks it in; the contract that results is the UI's, validated by
artio-run inside the page, and written to disk through the API's own
write endpoint at the end.
"""
import json
import os
import sys
import time
import urllib.request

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


API = "http://127.0.0.1:" + _port("ARTIO_INGEST_API_PORT", "8081")
UI = "http://127.0.0.1:" + _port("ARTIO_INGEST_UI_PORT", "5173") + "/"


def api(method, path, body=None):
    req = urllib.request.Request(API + path, method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Content-Type": "application/json"})
    # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- API is http://127.0.0.1:$ARTIO_INGEST_API_PORT (_port, ports.env); paths are this script's own routes
    with urllib.request.urlopen(req, timeout=600) as r:  # nosec B310 -- API is http://127.0.0.1:$ARTIO_INGEST_API_PORT (_port, ports.env); paths are this script's own routes
        return json.loads(r.read() or b"{}")


def main():
    spec = json.load(open(sys.argv[1]))
    # The specs name this machine's Kafka at its default port; type the one
    # ports.sh recorded, as a person at this machine would.
    if spec.get("source", {}).get("kind") == "kafka":
        spec["source"]["brokers"] = "127.0.0.1:" + _port("ARTIO_KAFKA_PORT", "9094")
    # The spec names the demo's files relative to the demo, so it runs from any
    # checkout; the UI reads them from where its API runs, so they go in whole.
    demo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    for k in ("path", "copybook", "archive_to"):
        v = spec.get("source", {}).get(k)
        if isinstance(v, str) and v and not os.path.isabs(v):
            spec["source"][k] = os.path.join(demo, v)
    shots = sys.argv[2]
    out = sys.argv[3]
    edit = "--edit" in sys.argv[4:]
    name = spec["name"]
    n = [0]

    def shot(pg, label):
        n[0] += 1
        pg.screenshot(path=f"{shots}/{n[0]:02d}-{label}.png", full_page=True)
        print(f"[{name}] {n[0]:02d} {label}")

    def select_by_label(pg, index, label):
        pg.locator("select").nth(index).select_option(label=label)
        pg.wait_for_timeout(600)

    def select_in(scope, index, value):
        scope.locator("select").nth(index).select_option(value=value)

    with sync_playwright() as p:
        b = p.chromium.launch(
            # Headless on Linux (WSL included) with no GPU: without these the
            # page never settles and every click or screenshot waits it out,
            # as onboard-journey.mjs found first. Nothing drawn here needs one.
            args=["--disable-gpu", "--disable-software-rasterizer"] if sys.platform.startswith("linux") else [])
        pg = b.new_page(viewport={"width": 1400, "height": 900})
        pg.on("pageerror", lambda e: print(f"[{name}] page error: {e}"))
        pg.on("console", lambda m: print(f"[{name}] console {m.type}: {m.text[:300]}") if m.type in ("error", "warning") else None)
        pg.goto(UI); pg.wait_for_timeout(1500)
        shot(pg, "pipelines")

        if edit:
            # ---- open the existing draft: the change starts from what is there
            pg.get_by_role("button", name="Open existing").first.click(); pg.wait_for_timeout(1500)
            # A saved draft opens by name; a contract on disk is loaded from
            # the files the API found under the browse roots.
            draft_row = pg.locator("tr", has=pg.locator("strong", has_text=name))
            if draft_row.count():
                draft_row.first.get_by_role("button").first.click()
            else:
                pg.get_by_placeholder("Filter files…").fill(f"contracts/{name}.yaml"); pg.wait_for_timeout(1500)
                pg.locator("tr").filter(has_text=f"contracts/{name}.yaml").first.get_by_role("button", name="Load").click()
            pg.wait_for_timeout(2500)
            shot(pg, "opened-existing")
            pg.locator("button.nav-item", has_text="Sources").click(); pg.wait_for_timeout(800)
        else:
            # ---- name it
            pg.get_by_role("button", name="New pipeline").first.click(); pg.wait_for_timeout(500)
            pg.locator("input").nth(0).fill(name); pg.wait_for_timeout(300)

        # ---- source
        pg.get_by_role("button", name="Sources").click(); pg.wait_for_timeout(800)
        src = spec["source"]
        select_by_label(pg, 0, src["kind"])
        if src["kind"] == "copybook":
            pg.get_by_placeholder("/data/CUSTOMER.EBCDIC").fill(src["path"])
            pg.get_by_placeholder("/data/customers.cpy").fill(src["copybook"])
            pg.get_by_placeholder("cp037").fill(src.get("code_page", "cp037"))
            if src.get("archive_to"):
                # The contract's last word on a file: where it goes once ingested.
                pg.get_by_placeholder("/data/archive").fill(src["archive_to"])
            pg.wait_for_timeout(400)
        elif src["kind"] == "kafka":
            # A stream is connection-shaped: the brokers on the connection,
            # shared between pipelines; the topic on the job.
            if pg.locator("tr", has_text=src["connection"]).count() == 0:
                pg.get_by_role("button", name="New connection").click(); pg.wait_for_timeout(400)
                pg.get_by_placeholder("warehouse-dev").fill(src["connection"])
                pg.get_by_label("Engine").select_option("kafka")
                pg.get_by_placeholder("localhost:9092").fill(src["brokers"])
                shot(pg, "new-connection")
                pg.get_by_role("button", name="Save connection").click(); pg.wait_for_timeout(1200)
                shot(pg, "connection-saved")
            use = pg.locator("tr", has_text=src["connection"]).get_by_role("button", name="Use")
            if use.count():
                use.click(); pg.wait_for_timeout(1500)
            pg.get_by_placeholder("claims-stream").fill(src["topic"]); pg.wait_for_timeout(400)
        else:
            if (src.get("dsn_env") or src.get("dsn_ref")) and pg.locator("tr", has_text=src["connection"]).count() == 0:
                # The connection is declared in the page, by reference: the
                # DSN's environment variable, never the DSN.
                pg.get_by_role("button", name="New connection").click(); pg.wait_for_timeout(400)
                pg.get_by_placeholder("warehouse-dev").fill(src["connection"])
                pg.get_by_label("Engine").select_option(src["kind"])
                if src.get("dsn_ref"):
                    # A credential by reference — the estate's Vault — rather
                    # than an environment variable's name; never a value.
                    pg.get_by_placeholder("vault:secret/data/artio/kyc#dsn").fill(src["dsn_ref"])
                else:
                    pg.get_by_placeholder("ARTIO_DSN_WAREHOUSE").fill(src["dsn_env"])
                shot(pg, "new-connection")
                pg.get_by_role("button", name="Save connection").click(); pg.wait_for_timeout(1200)
                shot(pg, "connection-saved")
            use = pg.locator("tr", has_text=src["connection"]).get_by_role("button", name="Use")
            if use.count():
                use.click(); pg.wait_for_timeout(1500)
            # (an opened contract already uses its connection: nothing to click)
            select_by_label(pg, 2, src["table"])
        shot(pg, "source")
        pg.get_by_role("button", name="Read schema").click()
        # The button reads "Reading…" until the sample is decoded; a 6 GB
        # mainframe file takes longer than a table.
        # A file source moves straight to Classify once its sample is decoded;
        # a table source stays on Sources with the button re-enabled.
        for _ in range(900):
            pg.wait_for_timeout(1000)
            if pg.get_by_role("button", name="Run classification").count():
                break
            if pg.get_by_role("button", name="Read schema").count() and pg.get_by_role("button", name="Read schema").is_enabled():
                break
        pg.wait_for_timeout(1500)
        shot(pg, "schema-read")

        # ---- classify
        pg.locator("button.nav-item", has_text="Classify").click(); pg.wait_for_timeout(1000)
        for region in spec.get("regions", []):
            pg.get_by_role("button", name=region).first.click(); pg.wait_for_timeout(200)
        pg.get_by_role("button", name="Run classification").click()
        for _ in range(180):
            pg.wait_for_timeout(1000)
            if " accepted" in pg.locator("body").inner_text():
                break
        pg.wait_for_timeout(800)
        shot(pg, "classified")
        for col, d in spec.get("decisions", {}).items():
            row = pg.locator("tr", has=pg.locator("td strong", has_text=col)).filter(has_text=col).first
            if row.count() == 0 or (row.locator("select").count() == 0
                                     and row.get_by_role("button", name="classify by hand").count() == 0):
                # An opened contract's decisions are already made and shown
                # decided; only a column the classifier newly proposes, or one
                # the reviewer declares by hand, is open.
                print(f"[{name}] {col}: already decided, left as it is")
                continue
            # Rows the classifier said nothing about are declared by hand.
            if row.get_by_role("button", name="classify by hand").count():
                row.get_by_role("button", name="classify by hand").click(); pg.wait_for_timeout(300)
                row = pg.locator("tr", has=pg.locator("td strong", has_text=col)).filter(has_text=col).first
            select_in(row, 0, d["class"]); pg.wait_for_timeout(200)
            select_in(row, 1, d["mode"]); pg.wait_for_timeout(300)
            if d["mode"] in ("fpe", "pseudonymize"):
                select_in(row, 2, d.get("tweak_scope", "column"))
            elif d["mode"] == "encrypt":
                select_in(row, 2, d["subject_column"])
                row.get_by_placeholder("subject type (customer, patient…)").fill(d["subject_type"])
            elif d["mode"] == "mask" and d.get("mask_keep_last"):
                row.locator("input[type=number]").fill(str(d["mask_keep_last"]))
            pg.wait_for_timeout(200)
            row.locator("input[type=checkbox]").check()
            pg.wait_for_timeout(200)
        shot(pg, "decisions")

        # ---- contract
        pg.locator("button.nav-item", has_text="Contract").click(); pg.wait_for_timeout(1500)
        # ---- the columns the pipeline adds that the record does not carry (the Contract page's mapping panel)
        if spec.get("added"):
            for a in spec["added"]:
                # An opened contract already carries its added columns.
                if pg.locator(f'input[value="{a["name"]}"]').count():
                    continue
                pg.get_by_role("button", name="Add column").click(); pg.wait_for_timeout(300)
                pg.get_by_placeholder("processed_ts").last.fill(a["name"])
                row = pg.locator("tr, div", has=pg.get_by_placeholder("processed_ts").last).last
                sel = row.locator("select").last
                sel.select_option(label=a["type"]); pg.wait_for_timeout(200)
                pg.get_by_placeholder("${run.started_at} or a literal").last.fill(a["value"])
                pg.wait_for_timeout(300)
            shot(pg, "added-column")

        dst = spec["destination"]
        # The catalog picker is the select that offers the catalog, wherever it
        # sits: the mapping panel's added columns put their type selects first.
        sels = pg.locator("select")
        for i in range(sels.count()):
            opts = [o.strip() for o in sels.nth(i).locator("option").all_inner_texts()]
            m = [o for o in opts if o.startswith(dst["catalog"])]
            if m:
                sels.nth(i).select_option(label=m[0]); break
        else:
            raise RuntimeError("no catalog picker offers " + dst["catalog"])
        pg.wait_for_timeout(1500)
        # The namespace is a picker once the catalog holds namespaces, and a
        # free-form box while it holds none; a new namespace is typed either way.
        ns_box = pg.get_by_role("textbox", name="Namespace")
        picked = False
        sels = pg.locator("select")
        for i in range(sels.count()):
            opts = [o.strip() for o in sels.nth(i).locator("option").all_inner_texts()]
            if dst["namespace"] in opts and "iceberg" not in opts and "append" not in opts:
                sels.nth(i).select_option(label=dst["namespace"]); picked = True
                break
        if not picked:
            ns_box.fill(dst["namespace"])
        pg.wait_for_timeout(1500)
        # The table control is a free-form box while the namespace is empty in
        # the catalog, and a picker plus a "New table name" box once it holds
        # tables; both are handled.
        shot(pg, "destination-namespace")
        print("[debug] inputs:", [(pg.locator("input").nth(i).get_attribute("placeholder"), pg.locator("input").nth(i).get_attribute("type")) for i in range(pg.locator("input").count()) if pg.locator("input").nth(i).get_attribute("type") != "checkbox"])
        print("[debug] selects:", [[o.strip() for o in pg.locator("select").nth(i).locator("option").all_inner_texts()][:6] for i in range(pg.locator("select").count())][:4])
        print("[debug] labels:", [t.strip()[:30] for t in pg.locator("label").all_inner_texts()][:8])
        new_name = pg.locator("label", has_text="New table name").locator("input")
        if new_name.count():
            new_name.fill(dst["table"])
        elif pg.get_by_placeholder("raw.customers").count():
            pg.get_by_placeholder("raw.customers").fill(dst["table"])
        else:
            pg.get_by_role("textbox", name="Table").fill(dst["table"])
        pg.wait_for_timeout(1500)
        body = pg.locator("body").inner_text()
        if "not in this catalog yet" in body:
            pg.locator("label", has_text="Create it on the first run").locator("input").check(); pg.wait_for_timeout(300)
        # The merge block: flow, load mode, keys, watermark, landed prefix.
        def sel_by_prefix(prefix):
            sels = pg.locator("select")
            for i in range(sels.count()):
                opts = sels.nth(i).locator("option").all_inner_texts()
                m = [o for o in opts if o.strip().startswith(prefix)]
                if m:
                    sels.nth(i).select_option(label=m[0].strip()); pg.wait_for_timeout(800); return
            raise RuntimeError(prefix)
        sel_by_prefix(dst["flow"])
        sel_by_prefix(dst["load_mode"])
        if dst.get("partition_by"):
            # snapshot: the column the table is partitioned by and the run owns one value of
            pg.get_by_placeholder("business_date").fill(dst["partition_by"]); pg.wait_for_timeout(300)
        if dst.get("schema_evolution"):
            # what a run may do when the file has columns the table lacks
            sels = pg.locator("select")
            for i in range(sels.count()):
                vals = [o.get_attribute("value") for o in sels.nth(i).locator("option").all()]
                if "add" in vals and "force" in vals:
                    sels.nth(i).select_option(value=dst["schema_evolution"]); pg.wait_for_timeout(300); break
        # Mirrors: further locations every shard is written to in the same
        # pass; and the catalogs told about those copies. An opened contract
        # already has its own, so only what is missing is added.
        present = [v for v in pg.get_by_placeholder("gs://dr/customer").all_inner_texts()] if False else []
        boxes = pg.get_by_placeholder("gs://dr/customer")
        present = [boxes.nth(i).input_value().strip().rstrip("/") for i in range(boxes.count())]
        for m in dst.get("mirrors", []):
            if m.rstrip("/") in present:
                continue
            pg.get_by_role("button", name="Add location").click(); pg.wait_for_timeout(300)
            boxes = pg.get_by_placeholder("gs://dr/customer")
            boxes.nth(boxes.count() - 1).fill(m); pg.wait_for_timeout(400)
        for a in dst.get("catalogs_also", []):
            rows = pg.locator("select", has=pg.locator("option", has_text="choose a catalog"))
            chosen = [rows.nth(i).input_value() for i in range(rows.count())]
            if a["catalog"] in chosen:
                continue
            pg.get_by_role("button", name="Add catalog").click(); pg.wait_for_timeout(300)
            rows = pg.locator("select", has=pg.locator("option", has_text="choose a catalog"))
            row = rows.nth(rows.count() - 1)
            opts = [o.strip() for o in row.locator("option").all_inner_texts()]
            row.select_option(label=[o for o in opts if o.startswith(a["catalog"])][0]); pg.wait_for_timeout(300)
            # the mirror select sits right after the catalog select in the row
            allsel = pg.locator("select")
            for i in range(allsel.count()):
                vals = [o.get_attribute("value") for o in allsel.nth(i).locator("option").all()]
                if a["mirror"].rstrip("/") in vals and "choose a catalog" not in [o.strip() for o in allsel.nth(i).locator("option").all_inner_texts()]:
                    allsel.nth(i).select_option(value=a["mirror"].rstrip("/")); break
            pg.wait_for_timeout(300)
        if dst.get("mirrors") or dst.get("catalogs_also"):
            shot(pg, "mirrors-and-catalogs")
        for key in dst.get("keys", []):
            pg.locator("button.pill", has_text=key).first.click(); pg.wait_for_timeout(300)
        if dst.get("watermark"):
            sel_by_prefix(dst["watermark"])
        if dst.get("landed_prefix"):
            pg.get_by_placeholder("s3://bucket/landed  ·  file:///path/landed").fill(dst["landed_prefix"])
        if dst.get("shard_mb"):
            pg.get_by_placeholder("128").fill(str(dst["shard_mb"]))
        pg.get_by_placeholder("what this pipeline is for, and who owns it").fill(spec.get("description", ""))
        pg.get_by_placeholder("who reviewed the classification").fill(spec.get("accepted_by", ""))
        if spec.get("row_count_min"):
            # An opened contract may carry the guard already; then there is nothing to add.
            add = pg.locator("div", has_text="row_count_min").get_by_role("button", name="Add").last
            if add.count() and add.is_enabled():
                add.click(); pg.wait_for_timeout(400)
        pg.wait_for_timeout(500)
        shot(pg, "contract")
        pg.get_by_role("button", name="Validate and save").click()
        for _ in range(60):
            pg.wait_for_timeout(1000)
            t = pg.locator("body").inner_text()
            if "Valid" in t or "invalid" in t.lower():
                break
        pg.wait_for_timeout(1000)
        shot(pg, "validated")
        t = pg.locator("body").inner_text()
        i = t.find("ARTIO-RUN VALIDATE")
        print(f"[{name}] validate:", t[i:i + 200].replace("\n", " | ") if i >= 0 else t[:300].replace("\n", " | "))
        b.close()

    # The contract the UI produced, written where the runner will read it.
    r = api("GET", f"/v1/drafts/{name}/contract")
    if r.get("validation", {}).get("ok") is False or r.get("warnings"):
        print(f"[{name}] warnings:", r.get("warnings"))
    # Absolute, because the API resolves a relative path against its own
    # working directory and confines writes to ARTIO_BROWSE_ROOTS.
    api("POST", f"/v1/drafts/{name}/write", {"path": os.path.abspath(out)})
    print(f"[{name}] wrote {out}")


if __name__ == "__main__":
    main()
