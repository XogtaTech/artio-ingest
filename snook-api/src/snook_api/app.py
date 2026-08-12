"""snook-api — the authoring control plane.

Dev-phase only. secure-ingestion-design.md and ui-integration-design.md §0.1 are
explicit that this never runs in the execution phase: it authors a contract,
writes it to git, and stops. Nothing here is on a production path, and the run
path stays pure Go with no Python anywhere near it.

    uvicorn snook_api.app:app --reload --port 8080
"""

from __future__ import annotations

import functools

from fastapi import FastAPI, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from pydantic import BaseModel, Field

from .classifier import Classifier
from .regions import ENTITY_CLASS, catalogue
from .sources import Connection, SampleError, fetch_sample
from .store import ConnectionStore, credential_state, state_file

app = FastAPI(
    title="snook-api",
    description="Contract authoring and column classification. Dev-phase only.",
    version="0.1.0",
)

# The UI runs from Vite's dev server on another port. This is a development
# tool on a development machine; it is not deployed and does not authenticate.
app.add_middleware(
    CORSMiddleware, allow_origins=["*"], allow_methods=["*"], allow_headers=["*"],
)

REVIEW_NOTICE = (
    "PROPOSALS ONLY. Classification is a helper, not the classification. Every "
    "column must be vetted by a subject-matter or business expert who knows what "
    "it holds and what depends on it downstream. An unreviewed proposal set makes "
    "a contract that looks authoritative and is merely plausible."
)


@functools.lru_cache(maxsize=8)
def _classifier(regions_key: str) -> Classifier:
    """One Classifier per region set. Building one loads a spaCy model, which is
    slow enough that doing it per request would make the UI feel broken."""
    return Classifier(regions=[r for r in regions_key.split(",") if r])


class RegionOut(BaseModel):
    code: str
    name: str
    entities: list[str]
    actionable_entities: list[str]
    recognizer_count: int


@app.get("/v1/regions", response_model=list[RegionOut], tags=["classification"])
def list_regions() -> list[RegionOut]:
    """Selectable jurisdictions.

    This is a required choice, not a preference with a safe default. Presidio's
    default registry is US-only, so a Canadian deployment that never chooses gets
    no CA_SIN — and a missing recogniser is invisible, because a column that
    returns nothing looks like a column with nothing in it.

    Selecting everything is not the safe answer either: AU_TFN fires on Canadian
    SINs, both being nine-digit checksummed identifiers. Choose the jurisdictions
    the data actually spans.
    """
    out = []
    for code, region in sorted(catalogue().items()):
        out.append(RegionOut(
            code=region.code, name=region.name, entities=sorted(region.entities),
            actionable_entities=sorted(region.actionable_entities),
            recognizer_count=len(region.recognizers),
        ))
    return out


# Connections persist to a local file so they survive a restart. Credentials do
# not: the file carries dsn_env, the *name* of an environment variable, in the
# same spirit as dsn_ref in the job contract. See store.py.
CONNECTIONS = ConnectionStore()


class ConnectionIn(BaseModel):
    name: str
    kind: str = Field(description="postgres | mysql | sqlite | csv | jsonl | copybook")
    environment: str = Field(default="dev", description="dev | prod")
    dsn: str | None = Field(
        default=None,
        description="Literal DSN. Held in memory for this process only and never "
                    "written to disk — prefer dsn_env.")
    dsn_env: str | None = Field(
        default=None,
        description="Name of an environment variable holding the DSN. This is what "
                    "persists; the value never touches disk.")
    table: str | None = None
    query: str | None = None
    path: str | None = None
    copybook: str | None = None
    code_page: str = "cp037"


def _with_state(conn: Connection) -> dict:
    d = conn.to_dict()
    d["credential"] = credential_state(conn)
    return d


@app.get("/v1/connections", tags=["sources"])
def list_connections() -> list[dict]:
    return [_with_state(c) for c in CONNECTIONS.all()]


@app.post("/v1/connections", tags=["sources"], status_code=201)
def create_connection(payload: ConnectionIn) -> dict:
    conn = Connection(**payload.model_dump())
    CONNECTIONS.put(conn)
    return _with_state(conn)


@app.delete("/v1/connections/{name}", tags=["sources"], status_code=204)
def delete_connection(name: str) -> None:
    if not CONNECTIONS.delete(name):
        raise HTTPException(404, f"no connection {name!r}")


@app.get("/v1/state", tags=["ops"])
def state() -> dict:
    """Where connections are stored, so an operator can find and inspect it."""
    return {
        "connections_file": str(state_file()),
        "exists": state_file().is_file(),
        "connection_count": len(CONNECTIONS.all()),
        "credentials_stored": False,
    }


@app.post("/v1/discoveries", tags=["sources"])
def discover(connection: str, limit: int = 200) -> dict:
    """Fetch schema and a bounded sample from a source.

    The sample is read from the source and decoded the way the pipeline will
    decode it — a copybook goes through snook-decode, not through a text reader
    that would produce values which are wrong but plausible.
    """
    conn = CONNECTIONS.get(connection)
    if conn is None:
        raise HTTPException(404, f"no connection {connection!r}")
    try:
        sample = fetch_sample(conn, limit)
    except SampleError as exc:
        raise HTTPException(400, str(exc)) from exc
    return {
        "connection": conn.name, "decoder": sample.decoder,
        "columns": sample.columns, "row_count": sample.row_count,
        "warnings": sample.warnings,
    }


class ClassifyIn(BaseModel):
    regions: list[str] = Field(default_factory=list,
                               description="Region codes; GLOBAL is always included.")
    connection: str = Field(description="Registered connection to sample from.")
    max_rows: int = Field(default=200, ge=1, le=5000)
    threshold: float = Field(default=0.4, ge=0.0, le=1.0)


class ClassifyOut(BaseModel):
    review_required: str
    regions_used: list[str]
    recognizers_registered: int
    rows_sampled: int
    decoder: str
    warnings: list[str]
    columns: list[dict]


@app.post("/v1/classifications", response_model=ClassifyOut, tags=["classification"])
def classify(payload: ClassifyIn) -> ClassifyOut:
    """Classify a source's columns.

    Takes a *connection*, not data. A sample pasted into a form is somebody's
    idea of the data; the point of classification is to look at the data.
    """
    conn = CONNECTIONS.get(payload.connection)
    if conn is None:
        raise HTTPException(404, f"no connection {payload.connection!r}")
    try:
        sample = fetch_sample(conn, payload.max_rows)
    except SampleError as exc:
        raise HTTPException(400, str(exc)) from exc
    if not sample.rows:
        raise HTTPException(400, "sample returned no rows")

    clf = _classifier(",".join(sorted(r.upper() for r in payload.regions)))
    proposals = clf.classify_table(sample.rows, threshold=payload.threshold)

    return ClassifyOut(
        review_required=REVIEW_NOTICE,
        regions_used=sorted({"GLOBAL", *(r.upper() for r in payload.regions)}),
        recognizers_registered=len(clf.registered),
        rows_sampled=sample.row_count,
        decoder=sample.decoder,
        warnings=sample.warnings,
        columns=[p.to_dict() for p in proposals],
    )


class AcceptedColumn(BaseModel):
    name: str
    data_class: str = Field(alias="class")
    mode: str
    tweak_scope: str | None = None
    classified_by: str | None = None

    model_config = {"populate_by_name": True}


class ContractIn(BaseModel):
    vault: str = "vault-prod"
    requires_seed: bool = False
    luhn_scan: str | None = "fail"
    columns: list[AcceptedColumn]


@app.post("/v1/contracts/tokenization", tags=["contract"])
def render_tokenization_block(payload: ContractIn) -> dict:
    """Render the accepted proposals as the contract's tokenization block.

    Only accepted columns arrive here. The API does not decide what is accepted:
    that is the review step, and skipping it is the failure this whole design is
    arranged against.
    """
    block: dict = {"vault": payload.vault, "fail_policy": "closed", "columns": []}
    if payload.requires_seed:
        block["requires_seed"] = True

    for col in payload.columns:
        if col.data_class not in ("pci", "pii"):
            raise HTTPException(400, f"{col.name}: class must be pci or pii")
        if col.mode not in ("vault-token", "fpe"):
            raise HTTPException(400, f"{col.name}: mode must be vault-token or fpe")

        entry: dict = {"name": col.name, "class": col.data_class, "mode": col.mode}
        if col.classified_by:
            entry["classified_by"] = col.classified_by
        if col.mode == "fpe":
            if not col.tweak_scope:
                raise HTTPException(
                    400,
                    f"{col.name}: fpe needs a tweak_scope. It has no default on "
                    f"purpose — omitting it leaves cross-dataset linkage undecided, "
                    f"which turns an opt-in into an opt-out.")
            entry["tweak_scope"] = col.tweak_scope
        if col.data_class == "pci" and col.mode == "fpe":
            raise HTTPException(
                400,
                f"{col.name}: a pci column running as fpe is NOT PCI-descoped. "
                f"That requires an acknowledged downgrade block, which the UI must "
                f"capture explicitly — it is not something this endpoint will infer.")
        block["columns"].append(entry)

    if payload.luhn_scan:
        block["dlp"] = {"luhn_scan": payload.luhn_scan}
    return {"review_required": REVIEW_NOTICE, "tokenization": block}


@app.get("/v1/health", tags=["ops"])
def health() -> dict:
    return {"status": "ok", "entities_mapped": len(ENTITY_CLASS)}
