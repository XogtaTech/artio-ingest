"""Drive the real browser through the whole authoring journey.

postgres (docker) -> artio-ingest-api -> artio-ingest-ui -> contract written by the UI
-> artio-run -> Iceberg table created in the REST catalog on MinIO
-> read back independently with pyiceberg.

Journey: New pipeline -> Sources (postgres connection, live table list,
Read schema) -> Contract page (catalog, namespace, NEW table name ->
create-if-absent notice + checkbox, upsert mode, merge-key pill)
-> Generate and validate (engine-backed, in page) -> Write contract to disk.
"""
from playwright.sync_api import sync_playwright

DEST_TABLE = os_environ_dest = None  # overwritten below
import os

DEST_TABLE = os.environ.get("E2E_DEST_TABLE", "raw.ui_e2e_v2")
CONNECTION = os.environ.get("E2E_CONNECTION", "pg-e2e")
SOURCE_TABLE = os.environ.get("E2E_SOURCE_TABLE", "public.customers")
OUT_PATH = os.environ.get("E2E_OUT", "/home/artio/artio-e2e/ui-e2e-v2.yaml")


def sel_by_option(pg, prefix):
    sels = pg.locator("select")
    for i in range(sels.count()):
        opts = sels.nth(i).locator("option").all_inner_texts()
        match = [o for o in opts if o.strip().startswith(prefix)]
        if match:
            sels.nth(i).select_option(label=match[0].strip())
            pg.wait_for_timeout(900)
            return i
    raise RuntimeError(f"option {prefix!r} not found")


with sync_playwright() as p:
    b = p.chromium.launch()
    pg = b.new_page(viewport={"width": 1400, "height": 900})
    pg.goto("http://localhost:5173/")
    pg.wait_for_timeout(1500)

    pg.get_by_role("button", name="New pipeline").click(); pg.wait_for_timeout(500)
    pg.locator("input").nth(0).fill("ui-e2e-customers"); pg.wait_for_timeout(300)

    # Source: postgres connection, live table picker, real discovery.
    pg.get_by_role("button", name="Sources").click(); pg.wait_for_timeout(600)
    sel_by_option(pg, "postgres")
    use_buttons = pg.get_by_role("button", name="Use")
    for i in range(use_buttons.count()):
        use_buttons.nth(i).click(); pg.wait_for_timeout(250)
        if pg.locator("select").nth(1).input_value() == CONNECTION:
            break
    pg.wait_for_timeout(1200)
    table_sel = pg.locator("select").nth(2)
    if table_sel.locator("option").count() > 1:
        table_sel.select_option(label=SOURCE_TABLE); pg.wait_for_timeout(600)
    pg.get_by_role("button", name="Read schema").click(); pg.wait_for_timeout(6000)
    assert "5 columns" in pg.locator("body").inner_text(), "discovery failed"
    print("[ui] source discovered: 5 columns")

    # Destination: catalog browse drives namespace/table pickers; a table
    # that is not there yet surfaces the create-if-absent decision.
    pg.locator("button.nav-item", has_text="Contract").click(); pg.wait_for_timeout(1000)
    sel_by_option(pg, "minio-cloud")
    ns_input = pg.get_by_placeholder("raw")
    if ns_input.count():
        ns_input.fill("raw"); pg.wait_for_timeout(1500)
    tbl_select = None
    sels = pg.locator("select")
    for i in range(sels.count()):
        opts = sels.nth(i).locator("option").all_inner_texts()
        if any(o.startswith("raw.") for o in opts):
            tbl_select = i
            break
    if tbl_select is not None and pg.locator(
            "label", has_text="New table name").locator("input").count():
        pg.locator("label", has_text="New table name").locator("input").fill(DEST_TABLE)
        print("[ui] named new table via 'New table name'")
    else:
        pg.get_by_placeholder("raw.customers").fill(DEST_TABLE)
        print("[ui] typed new table into free-form input")
    pg.wait_for_timeout(2000)
    body = pg.locator("body").inner_text()
    assert "not in this catalog yet" in body, "missing-table notice absent"
    cb = pg.locator("label", has_text="Create it on the first run").locator("input")
    cb.check(); pg.wait_for_timeout(400)
    print("[ui] create_if_absent checked through the UI")

    sel_by_option(pg, "upsert"); pg.wait_for_timeout(1200)
    pg.locator("button.pill", has_text="customer_id").first.click(); pg.wait_for_timeout(400)

    pg.get_by_role("button", name="Save draft").click(); pg.wait_for_timeout(1500)
    pg.get_by_role("button", name="Generate and validate").click(); pg.wait_for_timeout(3500)
    body = pg.locator("body").inner_text()
    idx = body.find("ARTIO-RUN VALIDATE")
    verdict = body[idx:idx + 80].split("\n")[1].strip() if idx >= 0 else "?"
    print("[ui] artio-run validate:", verdict)
    assert verdict == "Valid", body[idx:idx + 300]

    pg.get_by_placeholder("/path/to/contracts  or  …/claims.yaml").fill(OUT_PATH)
    pg.get_by_role("button", name="Write contract to disk").click(); pg.wait_for_timeout(2500)
    body = pg.locator("body").inner_text()
    wrote = [l for l in body.split("\n") if l.startswith(("Wrote", "Replaced"))]
    assert wrote, "contract was not written"
    print("[ui]", wrote[0])
    b.close()
