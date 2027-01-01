"""artio-ingest-api — the authoring control plane.

Dev-phase only. secure-ingestion-design.md and ui-integration-design.md §0.1 are
explicit that this never runs in the execution phase: it authors a contract,
writes it to git, and stops. Nothing here is on a production path, and the run
path stays pure Go with no Python anywhere near it.

    uvicorn artio_ingest_api.app:app --reload --port 8080
"""

from __future__ import annotations

import functools
import hashlib
import os
import pathlib
import tempfile
from dataclasses import replace
from datetime import datetime, timezone
from typing import Literal

from fastapi import FastAPI, HTTPException, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

from .browse import BrowseError, browse, ensure_within_roots
from .browse import roots as browse_roots
from .classifier import Classifier
from . import licence
from .mapping import build as build_mapping, live_table_columns
from .regions import ENTITY_CLASS, catalogue
from . import nativepick
from . import sourceref
from . import auth as artio_auth
from .sources import Connection, SampleError, describe_keys, fetch_sample, list_tables
from . import onboard
from . import orchestra
from .contracts import (FLOWS, Draft, DraftStore, discover_contracts, flows_for,
                        import_contract, render, source_kind, to_yaml, validate)
from .dq import AGGREGATE_CHECKS, ALL_CHECKS, COLUMN_CHECKS, suggest, validate_rules
from .catalogs import (PROVIDERS, Catalog, CatalogsFileError, CatalogStore,
                       resolve as resolve_catalog)
from .catalogbrowse import CatalogError, browse_catalog
from . import egressproxy, obs, remotes, secretref
from .endpoints import check_artio_endpoint
from .store import ConnectionStore, credential_state, state_file

# The outbound proxy, read once at startup: a malformed HTTPS_PROXY,
# HTTP_PROXY or NO_PROXY stops the API here, naming the variable; one in use
# is warned on stderr (credentials redacted) and reported by /v1/health.
EGRESS_PROXY = egressproxy.startup()

app = FastAPI(
    title="artio-ingest-api",
    description="Contract authoring and column classification. Dev-phase only.",
    version="0.1.0",
)


@app.exception_handler(CatalogsFileError)
async def _catalogs_file_error(_request: Request, exc: CatalogsFileError) -> JSONResponse:
    # The environment's catalogs file is wrong: said, with the entry and the
    # key, rather than answered as if the environment had no lakes.
    return JSONResponse(status_code=500, content={"detail": str(exc)})

def _allowed_origins() -> list[str]:
    """Browser origins allowed to call this API.

    With no authentication anywhere, CORS is the only thing standing between
    this API and any web page a developer happens to have open: a page on the
    internet can fetch localhost freely, and allow_origins=["*"] lets it *read
    the responses* — which here are file listings and data samples. The UI's
    dev-server ports are therefore the whole default list; anything else must be
    named in ARTIO_API_ORIGINS (comma-separated) by someone who means it.
    """
    configured = os.environ.get("ARTIO_API_ORIGINS")
    if configured:
        return [o.strip() for o in configured.split(",") if o.strip()]
    return [
        "http://localhost:5173", "http://127.0.0.1:5173",
        "http://localhost:5174", "http://127.0.0.1:5174",
    ]


# The UI runs from Vite's dev server on another port. This is a development
# tool on a development machine; it is not deployed and does not authenticate —
# which is exactly why cross-origin access is confined rather than open.
app.add_middleware(
    CORSMiddleware, allow_origins=_allowed_origins(),
    allow_methods=["*"], allow_headers=["*"],
)

# Authentication per ARTIO_AUTH: none (default — the loopback posture this
# tool was built for), basic (HTTP Basic bound against LDAP), or oidc
# (Authorization Code flow against any standard issuer). Installs nothing and
# costs nothing in the default mode.
artio_auth.install(app)

# Request ids on every request and JSON logs carrying them, /v1/live and
# /v1/ready for whatever runs this, and /metrics for Prometheus. Readiness
# means the state directory can be written — the one thing every request
# needs — plus the licensed vault answering, when one is configured.
log = obs.install(app)


def _state_dir_writable() -> None:
    from .store import state_dir
    d = state_dir()
    d.mkdir(parents=True, exist_ok=True)
    probe = d / ".ready-probe"
    probe.write_text("")
    probe.unlink()


def _vault_answers() -> None:
    uri = (os.environ.get(licence.VAULT_URI_ENV) or "").strip()
    if not uri:
        return
    # Custody: https, or loopback http only under ARTIO_ALLOW_LOOPBACK_HTTP=1.
    check_artio_endpoint(licence.VAULT_URI_ENV, uri)
    # nosemgrep: python.lang.security.audit.dynamic-urllib-use-detected.dynamic-urllib-use-detected -- URI is ARTIO_VAULT_URI (licence.VAULT_URI_ENV) from the API's environment, set by the deployer, checked by check_artio_endpoint; fixed /live suffix
    with secretref.opener().open(uri.rstrip("/") + "/live", timeout=3) as resp:  # noqa: S310  # nosec B310 -- URI is ARTIO_VAULT_URI (licence.VAULT_URI_ENV) from the API's environment, set by the deployer, checked by check_artio_endpoint; fixed /live suffix
        if resp.status != 200:
            raise RuntimeError(f"vault answered {resp.status}")


obs.add_check("state_dir", _state_dir_writable)
obs.add_check("vault", _vault_answers)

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
from . import contracts
CONNECTIONS = ConnectionStore()
contracts.use_connections(CONNECTIONS)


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
    dsn_ref: str | None = Field(
        default=None,
        description="A credential reference the engine resolves at run time: env:NAME, "
                    "file:/path, vault:<mount>/data/<path>#<key>, awssm:<name>#<key>, "
                    "azkv:<vault>/<secret>. Persisted; never a value.")
    table: str | None = None
    query: str | None = None
    path: str | None = None
    copybook: str | None = None
    code_page: str = "cp037"
    brokers: str | None = Field(
        default=None,
        description="Bootstrap brokers for a stream source. An address, not a "
                    "credential, so it is stored as it is.")
    options: dict[str, str] = Field(
        default_factory=dict,
        description="A connector's own settings (host, user, schema, tls ...), "
                    "for a source read through a connector. Never a credential: "
                    "that is dsn_ref.")


_CREDENTIAL_OPTION_NAMES = ("password", "secret", "token", "pwd", "passwd")


def _with_state(conn: Connection) -> dict:
    d = conn.to_dict()
    d["credential"] = credential_state(conn)
    # The source decides which flows are possible; the UI should not offer the
    # rest. contract.go refuses extract-* on a files source and ingest-* on a
    # connected one.
    d["source_kind"] = source_kind(conn.kind)
    d["flows"] = list(flows_for(conn.kind))
    return d


@app.get("/v1/connections", tags=["sources"])
def list_connections() -> list[dict]:
    return [_with_state(c) for c in CONNECTIONS.all()]


@app.post("/v1/connections", tags=["sources"], status_code=201)
def create_connection(payload: ConnectionIn) -> dict:
    try:
        secretref.require_ref(payload.dsn_ref, "dsn_ref")
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    # Options are stored as they are, so one that is a credential would land on
    # disk; the engine refuses such a contract too, but here is before it is kept.
    bad = [k for k in payload.options if k.lower() in _CREDENTIAL_OPTION_NAMES]
    if bad:
        raise HTTPException(status_code=400, detail=(
            f"options {bad} look like credentials; a credential is a dsn_ref "
            f"(vault:, env:, file:), never an option"))
    conn = Connection(**payload.model_dump())
    CONNECTIONS.put(conn)
    return _with_state(conn)


@app.delete("/v1/connections/{name}", tags=["sources"], status_code=204)
def delete_connection(name: str) -> None:
    if not CONNECTIONS.delete(name):
        raise HTTPException(404, f"no connection {name!r}")


@app.get("/v1/source-kinds", tags=["sources"])
def source_kinds() -> list[dict]:
    """Every source the platform can read, and what each one needs supplied.

    The UI kept its own list of six, so mariadb, sqlserver, oracle, db2, sybase,
    parquet, avro and fixed could be run by the platform and not chosen in it.
    Serving the catalogue means a new driver appears in the picker without
    anyone remembering to edit the picker.
    """
    return sourceref.describe_kinds()


@app.get("/v1/connections/{name}/tables", tags=["sources"])
def connection_tables(name: str) -> dict:
    """What this database holds.

    Enumerating a catalog is a separate privilege from reading a table, and
    plenty of production accounts have the second without the first. A refusal
    is reported rather than raised so the UI can offer a text box instead of
    treating an unlistable database as an unusable one.
    """
    conn = CONNECTIONS.get(name)
    if conn is None:
        raise HTTPException(404, f"no connection {name!r}")
    if not sourceref.is_database(conn.kind):
        raise HTTPException(
            400, f"{name!r} is a {conn.kind} source; it has files, not tables")
    try:
        return {"tables": list_tables(conn), "listable": True, "detail": None}
    except SampleError as exc:
        return {"tables": [], "listable": False, "detail": str(exc)}


# Catalogs persist like connections, and for the same reason: an endpoint plus
# a reference to its credentials, shared by every pipeline that writes through
# it. The credential itself is never here.
CATALOGS = CatalogStore()
REMOTE = remotes.RemoteStore()


class CatalogIn(BaseModel):
    name: str
    provider: str = Field(default="rest", description=" | ".join(PROVIDERS))
    uri: str = ""
    props_ref: str | None = Field(
        default=None,
        description="Name of an environment variable holding the catalog "
                    "properties. The value never touches disk.")
    landed_prefix: str | None = Field(
        default=None,
        description="Where append lands files before they are committed. A "
                    "property of the storage behind the catalog, not of a job.")
    environment: str = "dev"


@app.get("/v1/catalogs", tags=["destination"])
def list_catalogs() -> list[dict]:
    return [c.to_dict() for c in CATALOGS.all()]


@app.post("/v1/catalogs", tags=["destination"], status_code=201)
def create_catalog(payload: CatalogIn) -> dict:
    if payload.provider not in PROVIDERS:
        raise HTTPException(
            400, f"provider {payload.provider!r} unknown ({' | '.join(PROVIDERS)})")
    try:
        return CATALOGS.put(Catalog(**payload.model_dump())).to_dict()
    except ValueError as exc:
        raise HTTPException(409, str(exc)) from exc


@app.delete("/v1/catalogs/{name}", tags=["destination"], status_code=204)
def delete_catalog(name: str) -> None:
    try:
        deleted = CATALOGS.delete(name)
    except ValueError as exc:
        raise HTTPException(409, str(exc)) from exc
    if not deleted:
        raise HTTPException(404, f"no catalog {name!r}")


@app.get("/v1/catalogs/{name}/browse", tags=["destination"])
def catalog_browse(name: str, namespace: str | None = None,
                   table: str | None = None) -> dict:
    """What is already in the catalog.

    Asking before authoring is the point: a destination used to be right or
    wrong only once a run had read the whole source and tried to commit. A
    catalog that cannot be enumerated reports why rather than raising, so the
    UI can fall back to a typed name.
    """
    cat = CATALOGS.get(name)
    if cat is None:
        raise HTTPException(404, f"no catalog {name!r}")
    try:
        return browse_catalog(cat, namespace=namespace, table=table)
    except CatalogError as exc:
        return {"ok": False, "detail": str(exc),
                "namespaces": [], "tables": [], "columns": [], "exists": None}


@app.get("/v1/state", tags=["ops"])
def state() -> dict:
    """Where connections are stored, so an operator can find and inspect it."""
    return {
        "connections_file": str(state_file()),
        "exists": state_file().is_file(),
        # nosemgrep: python.sqlalchemy.performance.performance-improvements.len-all-count -- false positive: CONNECTIONS is a ConnectionStore, not a SQLAlchemy query
        "connection_count": len(CONNECTIONS.all()),
        "credentials_stored": False,
    }


class JobSource(BaseModel):
    """What a job reads: a connection for the credential, and its own table or
    file. Either half may be omitted — a file source needs no connection, and a
    job that names nothing falls back to whatever its connection carries, which
    is what every draft authored before the split does."""
    connection: str | None = None
    source_table: str | None = None
    source_query: str | None = None
    source_path: str | None = None
    source_format: str | None = None
    copybook: str | None = None
    code_page: str | None = None
    archive_to: str | None = None
    encoding: str | None = None
    record_format: str | None = None
    layout: list[dict] = Field(default_factory=list)


def _resolve_job_source(spec: JobSource):
    """The connection object the samplers expect, built from the job's answer."""
    conn = None
    if spec.connection:
        conn = CONNECTIONS.get(spec.connection)
        if conn is None:
            raise HTTPException(404, f"no connection {spec.connection!r}")
    try:
        ref = sourceref.resolve(spec.model_dump(), conn)
    except sourceref.SourceError as exc:
        raise HTTPException(400, str(exc)) from exc
    if ref.category == sourceref.DATABASE and conn is None:
        raise HTTPException(
            400, f"a {ref.kind} source needs a connection for its credential")
    return sourceref.as_connection(ref, conn)


@app.post("/v1/discoveries", tags=["sources"])
def discover(connection: str | None = None, limit: int = 200,
             source: JobSource | None = None) -> dict:
    """Fetch schema and a bounded sample from a source.

    The sample is read from the source and decoded the way the pipeline will
    decode it — a copybook goes through artio-decode, not through a text reader
    that would produce values which are wrong but plausible.
    """
    # The connection may arrive as a query parameter (how this endpoint was
    # called before a job could name its own source) or in the body. An empty
    # body is still a JobSource object, so "source or ..." would silently
    # discard the query parameter and report that the job says nothing.
    spec = source or JobSource()
    if not spec.connection and connection:
        spec = spec.model_copy(update={"connection": connection})
    conn = _resolve_job_source(spec)
    try:
        sample = fetch_sample(conn, limit)
    except SampleError as exc:
        raise HTTPException(400, str(exc)) from exc
    return {
        "connection": conn.name, "decoder": sample.decoder,
        "columns": sample.columns,
        "fields": [f.to_dict() for f in sample.fields],
        "row_count": sample.row_count,
        "warnings": sample.warnings,
    }


class ClassifyIn(BaseModel):
    regions: list[str] = Field(default_factory=list,
                               description="Region codes; GLOBAL is always included.")
    connection: str | None = Field(
        default=None, description="Connection supplying the credential, for a database.")
    source_table: str | None = None
    source_query: str | None = None
    source_path: str | None = None
    source_format: str | None = None
    copybook: str | None = None
    code_page: str | None = None
    archive_to: str | None = None
    encoding: str | None = None
    record_format: str | None = None
    ascii_charset: str | None = None
    layout: list[dict] = Field(default_factory=list)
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
    # Framing and layout were dropped on the way in, so a variable-length file
    # was sampled as fixed and a positional file lost its positions. This path
    # reads values to decide what is protected, which makes decoding it the
    # wrong way worse here than anywhere else.
    conn = _resolve_job_source(JobSource(
        connection=payload.connection, source_table=payload.source_table,
        source_query=payload.source_query, source_path=payload.source_path,
        source_format=payload.source_format, copybook=payload.copybook,
        code_page=payload.code_page, archive_to=payload.archive_to, encoding=payload.encoding,
        record_format=payload.record_format, layout=payload.layout))
    try:
        sample = fetch_sample(conn, payload.max_rows)
    except SampleError as exc:
        raise HTTPException(400, str(exc)) from exc
    if not sample.rows:
        raise HTTPException(400, "sample returned no rows")

    clf = _classifier(",".join(sorted(r.upper() for r in payload.regions)))
    proposals = clf.classify_table(sample.rows, threshold=payload.threshold)

    columns = [p.to_dict() for p in proposals]
    warnings = list(sample.warnings)

    # A Parquet source is data somebody else already produced, and nothing here
    # can tell whether its values are raw. The class of a column is readable
    # from the values; whether they have already been through a protection step
    # is not. So a proposed mode would be a recommendation with nothing behind
    # it, and the safe default is to propose none and let the author say.
    #
    # This is about the default, not about a hazard the run would hit: a
    # contract that says none protects nothing, and one that says fpe protects
    # what it is given. The point is that accepting an unexamined default should
    # not be how a file of already-tokenized values gets tokenized again.
    #
    # The classification itself stands. What a column holds is a fact about the
    # data and worth recording either way — §4.2's split between classifying and
    # protecting exists for exactly this.
    if (payload.source_format or "").lower() == "parquet":
        proposed = [c["column"] for c in columns if c.get("mode")]
        for c in columns:
            if c.get("mode"):
                c["mode"] = "none"
        if proposed:
            warnings.append(
                f"This is a Parquet source, so protection is proposed as none for "
                f"{', '.join(sorted(proposed))} — the classification stands. Nothing "
                f"here can tell whether a file it did not produce already holds "
                f"protected values, so the choice is yours to make rather than a "
                f"default to accept. Set a mode per column if this source is raw.")

    return ClassifyOut(
        review_required=REVIEW_NOTICE,
        regions_used=sorted({"GLOBAL", *(r.upper() for r in payload.regions)}),
        recognizers_registered=len(clf.registered),
        rows_sampled=sample.row_count,
        decoder=sample.decoder,
        warnings=warnings,
        columns=columns,
    )


DRAFTS = DraftStore()


class DraftIn(BaseModel):
    """A contract being authored. Everything optional but the name — authoring is
    not one sitting, and a draft is saved long before it is complete."""
    name: str
    connection: str | None = None
    flow: str = "direct-ingest"
    fields: list[dict] = Field(default_factory=list)
    # Destination columns with no source column behind them: a process
    # timestamp, a batch date, a source-system label.
    added_columns: list[dict] = Field(default_factory=list)
    tokenization_columns: list[dict] = Field(default_factory=list)
    vault: str = "vault-prod"
    requires_seed: bool = False
    # Default None, not "fail": the engine does not yet perform the scan, so
    # a default here would put an inert control into every new draft.
    luhn_scan: str | None = None
    dest_format: str = "iceberg"
    dest_table: str | None = None
    # Nullable, like catalog_uri beside it: since the catalog became a
    # shared record, "no provider of my own — use the catalog's" is the
    # normal state. Typed as a plain str, it made a draft the API had
    # itself written unsaveable, so opening one and pressing Save
    # returned a validation error about a field nobody had touched.
    catalog_provider: str | None = None
    catalog_uri: str | None = None
    catalog_props_ref: str | None = None
    # The catalog this job writes through, by name.
    catalog: str | None = None
    create_if_absent: bool = False
    # What this job reads — see sourceref. A file source needs no
    # connection at all, so for those this is the only record of it.
    source_table: str | None = None
    source_query: str | None = None
    source_path: str | None = None
    source_format: str | None = None
    copybook: str | None = None
    code_page: str | None = None
    archive_to: str | None = None
    encoding: str | None = None
    # append | upsert only. artio-load has no scd2 mode and contract.go
    # refuses it at author time, so the API does not accept it either —
    # a mode that cannot run is not a mode this can save. The scd2
    # history block below is a different thing and stays: the engine
    # accepts it on an upsert.
    load_mode: Literal["append", "upsert", "snapshot"] = "append"
    # snapshot: the column the table is partitioned by; the run replaces its
    # own value's partition. Usually the added business_date.
    partition_by: str | None = None
    # Where append lands files before they are committed. The loader has always
    # required it; without it here the field could be typed on screen, dropped
    # silently on save, and missed again until the run had already read the
    # whole source.
    landed_prefix: str | None = None
    env_paths: dict[str, dict] = Field(
        default_factory=dict,
        description="Locations that differ from the authoring machine, keyed by "
                    "environment. The authored paths are the default for every "
                    "environment; this states only what differs.")
    mirrors: list[str] = Field(
        default_factory=list,
        description="Further locations every shard is written to, at the same "
                    "time as the primary. One read of the source; any location "
                    "failing fails the run.")
    catalogs_also: list[dict] = Field(
        default_factory=list,
        description="Further catalogs the same load is committed into, each over "
                    "one of the mirrors: [{catalog: <registered name>, mirror: <location>}]. "
                    "A mirror is a copy; this makes the copy a table there.")
    layout: list[dict] = Field(
        default_factory=list,
        description="Column positions for a positional file: "
                    "[{name, start, end}], 1-based and inclusive.")
    encoding: str | None = Field(
        default=None,
        description="ebcdic or ascii. A copybook source is EBCDIC; a positional "
                    "one is ASCII, and decoding one as the other succeeds while "
                    "producing rubbish.")
    source_no_header: bool = Field(
        default=False,
        description="The first line of a delimited file is data, not column "
                    "names. Columns arrive as c1, c2 … and are renamed by the "
                    "column mapping.")
    record_format: str | None = Field(
        default=None,
        description="How records are framed: fixed, rdw or bdw. Separate from "
                    "encoding — an EBCDIC file may be any of the three. Empty "
                    "means fixed.")
    ascii_charset: str | None = Field(
        default=None, pattern="^(ascii|latin1|windows-1252)$",
        description="Which ASCII variant a positional file uses.")
    split_strategy: str | None = Field(
        default=None, pattern="^(range|ntile|pagination)$",
        description="How a parallel read is divided. Empty lets the extractor "
                    "choose from what the column looks like.")
    source_delimiter: str | None = Field(
        default=None, max_length=1,
        description="Field separator for a delimited file. Empty means comma.")
    description: str | None = Field(
        default=None,
        description="What this pipeline is for. Carried into the contract and "
                    "the run manifest, where lineage reads it.")
    load_keys: list[str] = Field(default_factory=list)
    scd2_effective_from: str | None = Field(
        default=None,
        description="The timestamp column that orders a history block on an "
                    "upsert. The engine refuses the block without it.")
    scd2_effective_to_column: str | None = Field(
        default=None, description="Column holding the end of a version's life. "
                                  "The engine defaults it to EFFECTIVE_TO.")
    scd2_current_flag_column: str | None = Field(
        default=None, description="Optional column marking the current version.")
    scd2_end_of_time: str | None = Field(
        default=None, description="Value meaning 'still current'. The engine "
                                  "defaults it to 9999-12-31T00:00:00.")
    scd2_track_columns: list[str] = Field(
        default_factory=list,
        description="Columns whose change opens a new SCD2 version rather than "
                    "updating the current one.")
    watermark_column: str | None = None
    partition_column: str | None = None
    parallel: int = 0
    shard_bytes: int = Field(
        default=0,
        description="Roll the output to a new file at about this many bytes. "
                    "0 uses the engine default of 128MB. Smaller shards need "
                    "less memory while writing; larger ones make fewer objects.")
    tokenize_workers: int = Field(
        default=0, ge=0, le=64,
        description="Goroutines used to encipher one batch. 0 uses the "
                    "engine default of 4. Tokenization is the most "
                    "expensive part of a run, so this is the knob that "
                    "shortens a tight window — but the gain flattens past "
                    "about six, and this runs on the source system.")
    vault_concurrency: int = Field(
        default=0, ge=0, le=64,
        description="Tokenize requests in flight at once. 0 uses the engine "
                    "default of 4. This is load on the vault, a shared service, "
                    "rather than on the machine running the job.")
    decode_workers: int = Field(
        default=0, ge=0, le=64,
        description="Fixed-record ranges decoded concurrently. 0 or 1 reads "
                    "on a single core.")
    batch_rows: int = Field(
        default=0, ge=0, le=1_000_000,
        description="Records per decode batch. 0 uses the engine default of 8192.")
    vault_window: int = Field(
        default=0, ge=0, le=1_000_000,
        description="Values per vault request. 0 uses the engine default of 10000.")
    transfer_provider: str | None = None
    transfer_bucket: str | None = None
    transfer_dest_path: str | None = None
    transfer_auth_ref: str | None = None
    schema_evolution: str = Field(
        default="none", pattern="^(none|add|force)$",
        description="What a run may do when the written file has columns the "
                    "table lacks. none refuses; add appends them; force also "
                    "permits changes that can invalidate existing readers.")
    policy_schema_check: str = "fingerprint"
    policy_on_drift: str = "fail"
    dq_rules: list[dict] = Field(default_factory=list)
    # accepted_by is deliberately absent. It used to be here, and a field the
    # client fills in is a field an account-sharer fills in with somebody
    # else's name — which defeats the one thing §4.3 asks of it. The server
    # sets it from the session; see save_draft.


@app.get("/v1/dq/checks", tags=["contract"])
def dq_checks() -> dict:
    """The eight checks the engine knows, and what each one needs.

    The needs matter: contract.go validates only the check name and on_fail, so a
    rule missing its column is a *valid contract* that silently checks nothing.
    An editor that offers the wrong shape produces a gate somebody relies on and
    nothing enforces.
    """
    return {
        "column": {k: v for k, v in COLUMN_CHECKS.items()},
        "aggregate": {k: v for k, v in AGGREGATE_CHECKS.items()},
        "on_fail": ["fail", "warn"],
    }


class DQCheckIn(BaseModel):
    rules: list[dict]
    fields: list[dict] = Field(default_factory=list)


@app.post("/v1/dq/validate", tags=["contract"])
def dq_validate(payload: DQCheckIn) -> dict:
    """Check rule shapes — the part artio-run does not."""
    known = {f["name"] for f in payload.fields} if payload.fields else None
    problems = validate_rules(payload.rules, known)
    return {
        "ok": not problems,
        "problems": [{"index": p.index, "check": p.check, "problem": p.problem}
                     for p in problems],
    }


class DQSuggestIn(BaseModel):
    fields: list[dict] = Field(default_factory=list)
    proposals: list[dict] = Field(default_factory=list)


@app.post("/v1/dq/suggest", tags=["contract"])
def dq_suggest(payload: DQSuggestIn) -> dict:
    """Rules the schema and the classification obviously imply.

    Suggestions only. Nothing reaches a contract without someone choosing it, for
    the same reason classification proposals are not auto-accepted.
    """
    return {"suggestions": suggest(payload.fields, payload.proposals)}


@app.get("/v1/flows", tags=["contract"])
def list_flows() -> list[str]:
    return list(FLOWS)


class ImportIn(BaseModel):
    path: str
    name: str | None = None


@app.post("/v1/drafts/import", tags=["contract"])
def import_existing(payload: ImportIn) -> dict:
    """Load a contract YAML from disk into an editable draft.

    Contracts outlive the tool that wrote them — committed to git, hand-edited,
    written by an older version. Without a way back in, the UI can only author
    and never inspect, which makes it a generator rather than an editor.
    """
    try:
        draft, notes = import_contract(payload.path, payload.name)
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc
    draft.updated_at = datetime.now(timezone.utc).isoformat(timespec="seconds")
    DRAFTS.put(draft)
    return {"draft": draft.to_dict(), "notes": notes}


@app.get("/v1/contracts/discover", tags=["contract"])
def find_contracts(roots: str = "") -> list[dict]:
    """Contract files found on disk, so a path does not have to be typed.

    Confined to the browse roots (ARTIO_BROWSE_ROOTS). With none named in the
    request, looks where this platform writes contracts: those roots when the
    deployment sets them, the run state directory, the working directory and
    the test bed, leaving out any that the roots do not cover.
    """
    if roots:
        paths = [r for r in roots.split(",") if r.strip()]
    else:
        # The places this deployment browses come first: a contract the UI
        # wrote there is one the UI should find again.
        configured = browse_roots() if os.environ.get("ARTIO_BROWSE_ROOTS") else []
        paths = []
        for p in [*configured, state_file().parent, pathlib.Path.cwd(),
                  pathlib.Path.home() / "Desktop" / "xogtatech-platform" / "deploy"]:
            try:
                paths.append(str(ensure_within_roots(p)))
            except BrowseError:
                continue
    try:
        return discover_contracts(paths)
    except BrowseError as exc:
        raise HTTPException(400, str(exc)) from exc


@app.get("/v1/fs/browse", tags=["contract"])
def browse_fs(path: str = "") -> dict:
    """Directories and contract files at a path, for picking one by clicking.

    The browser's own file picker cannot serve here: it returns contents, never a
    path, and the API resolves contracts by path. So the server lists and the UI
    navigates — bounded to the roots in browse.py, because a filesystem endpoint
    with no boundary is a file-disclosure API however local the port is.
    """
    try:
        return browse(path or None)
    except BrowseError as exc:
        raise HTTPException(400, str(exc)) from exc


@app.get("/v1/drafts/{name}/mapping", tags=["contract"])
def draft_mapping(name: str) -> dict:
    """Every column: source, destination, and what happens to it in between.

    Available without running a classification, which is the point — a pipeline
    loaded from disk has its classification already recorded, and re-deriving it
    just to look at it would both waste a Spark run and risk showing something
    different from what was actually accepted.
    """
    draft = DRAFTS.get(name)
    if draft is None:
        raise HTTPException(404, f"no draft {name!r}")
    d = draft.to_dict()
    columns, catalog_error = live_table_columns(
        d.get("catalog_uri") or "", d.get("dest_table") or "")
    return build_mapping(d, columns, catalog_error)


@app.get("/v1/drafts", tags=["contract"])
def list_drafts() -> list[dict]:
    return [d.to_dict() for d in DRAFTS.all()]


@app.get("/v1/drafts/{name}", tags=["contract"])
def get_draft(name: str) -> dict:
    d = DRAFTS.get(name)
    if d is None:
        raise HTTPException(404, f"no draft {name!r}")
    return d.to_dict()


@app.put("/v1/drafts/{name}", tags=["contract"])
def save_draft(name: str, payload: DraftIn, request: Request) -> dict:
    """Save a draft, accepted classification decisions included.

    Those decisions are the expensive part: each one is meant to represent a
    conversation with someone who knows the data. Losing them to a reload asks
    for that conversation to happen twice, or — more likely — to be skipped.

    Which is why who had that conversation is recorded here rather than typed.
    `accepted_by` moves to the session identity whenever the accepted set of
    tokenization columns *changes*, and is carried forward untouched when it
    does not. Both halves matter: stamping it on every save would mean the
    last person to fix a typo is recorded as having vetted the classification,
    and never stamping it would leave §4.3's claim resting on a form field.
    """
    data = payload.model_dump()
    data["name"] = name
    data["updated_at"] = datetime.now(timezone.utc).isoformat(timespec="seconds")

    previous = DRAFTS.get(name)
    accepted = data.get("tokenization_columns") or []
    unchanged = previous is not None and (previous.tokenization_columns or []) == accepted
    if accepted and not unchanged:
        who, how = artio_auth.acting_identity(request)
        data["accepted_by"] = who or None
        data["accepted_at"] = data["updated_at"]
        data["accepted_auth"] = how
    elif previous is not None:
        data["accepted_by"] = previous.accepted_by
        data["accepted_at"] = previous.accepted_at
        data["accepted_auth"] = previous.accepted_auth
    # A publish stamps its own; carry the last one so reopening a draft does
    # not erase who put the current version in the repository.
    if previous is not None:
        data["committed_by"] = previous.committed_by
        data["committed_at"] = previous.committed_at
        data["committed_auth"] = previous.committed_auth

    DRAFTS.put(Draft(**data))
    return DRAFTS.get(name).to_dict()


@app.delete("/v1/drafts/{name}", tags=["contract"], status_code=204)
def delete_draft(name: str) -> None:
    if not DRAFTS.delete(name):
        raise HTTPException(404, f"no draft {name!r}")


@app.get("/v1/drafts/{name}/contract", tags=["contract"])
def render_contract(name: str) -> dict:
    """Render the full contract and run the engine's own validator over it.

    All nine blocks, not just tokenization: source, extract, schema, transfer,
    destination, policy, dq, run. A tool that emitted only the tokenization block
    would leave the actual contract to be written by hand, which is the work it
    exists to remove.
    """
    draft = DRAFTS.get(name)
    if draft is None:
        raise HTTPException(404, f"no draft {name!r}")
    try:
        doc = render(draft)
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc

    result = validate(doc)
    warnings = []

    # The source kind can veto the chosen flow, and the contract is then
    # rendered with a different one. That used to happen in silence: the draft
    # still said what the author picked, the contract said something else, and
    # nothing connected the two.
    rendered_flow = (doc.get("run") or {}).get("flow")
    if rendered_flow and rendered_flow != draft.flow:
        warnings.append(
            f"Flow {draft.flow!r} cannot be used with this source, so the "
            f"contract was rendered as {rendered_flow!r}. Set the flow to "
            f"{rendered_flow!r} on the draft if that is what you want.")

    # artio-run accepts a rule that carries no column. This does not: a gate that
    # enforces nothing is worse than no gate, because somebody is relying on it.
    shape_problems = validate_rules(draft.dq_rules,
                                    {f["name"] for f in draft.fields} or None)
    for prob in shape_problems:
        warnings.append(f"dq rule {prob.index} ({prob.check}): {prob.problem}")
    # §4.4 point 4: artio-run refuses a pci column carrying mode fpe without the
    # downgrade block. It is right to refuse, but "invalid contract" arrives
    # after the author has left the screen where the decision was made, so say
    # it here in terms of what to do about it.
    lic = licence.state()
    for col in draft.tokenization_columns:
        if not licence.needs_downgrade(col):
            continue
        name_ = col.get("name")
        if licence.downgrade_complete(col):
            warnings.append(
                f"{name_!r} is PCI protected by FPE, acknowledged by "
                f"{col.get('acknowledged_by')} at {col.get('acknowledged_at')}. "
                f"This column is NOT PCI-descoped — FPE is reversible with the "
                f"key. Every run reports it.")
            continue
        missing = ", ".join(licence.missing_downgrade_fields(col))
        warnings.append(
            f"{name_!r} is classified PCI but has mode fpe, which does NOT "
            f"provide PCI descoping. {lic.detail}. artio-run will refuse this "
            f"contract until the downgrade is acknowledged per column "
            f"(missing: {missing}). POST /v1/drafts/{name}/acknowledge-downgrade.")
    if draft.tokenization_columns and not draft.accepted_by:
        warnings.append(
            "Tokenization columns are present but nobody is recorded as having "
            "accepted them. §4.3: the evidence pack's claim is that a person "
            "declared these columns; a classifier output nobody vetted is not a "
            "declaration.")
    # How the source is read decides what a merge later costs, and the two
    # settings that decide it are chosen on different screens.
    #
    # A parallel extract partitioned on a column writes one file per range of
    # it, so partitioning on the merge key leaves each file holding a disjoint
    # band and an upsert rewrites only the bands it touches. Partitioning on
    # anything else leaves every file spanning the whole key space, and then
    # nothing can be excluded.
    #
    # Measured on 600,000 rows in twelve files with a batch of 30,000: banded,
    # one file was rewritten and 50,000 rows read; interleaved, the whole table.
    if draft.load_mode == "upsert" and draft.load_keys:
        merge_key = draft.load_keys[0]
        if draft.parallel and draft.parallel > 1:
            if not draft.partition_column:
                warnings.append(
                    f"Parallel extract with no partition_column, merging on "
                    f"{merge_key!r}. Setting partition_column to {merge_key!r} "
                    f"makes each written file hold a disjoint band of that key, "
                    f"so an upsert rewrites only the files it touches.")
            elif draft.partition_column != merge_key:
                warnings.append(
                    f"Extract partitions on {draft.partition_column!r} but the "
                    f"merge key is {merge_key!r}. Files will each span the whole "
                    f"range of {merge_key!r}, so no file can be excluded from a "
                    f"merge and every upsert rewrites the table. Partitioning on "
                    f"the merge key avoids that; partitioning on something else "
                    f"is a deliberate trade for how the source is read.")

    return {"name": name, "yaml": to_yaml(doc), "contract": doc,
            "validation": result, "warnings": warnings}


class WriteContractIn(BaseModel):
    path: str = Field(
        description="Where to write the contract. A .yaml or .yml file, or a "
                    "directory, in which case <name>.yaml is written inside it.")
    overwrite: bool = Field(
        default=True,
        description="Replace an existing file. Regenerating a contract is the "
                    "ordinary case, so this defaults to true; the response "
                    "always says whether a file was replaced.")


@app.post("/v1/fs/choose-folder", tags=["contract"])
def choose_folder(request: Request, kind: str = "folder",
                  prompt: str | None = None) -> dict:
    """Open the operating system's file or folder chooser.

    kind is "folder" (where to write a contract) or "file" (what to read).
    Both exist because every path in this tool was typed, and a path typed from
    memory is how a pipeline comes to name a file that is not there.


    The in-app browser works and stays, but it is a list of names in a page and
    the thing a person already knows how to use is the one their OS gives them —
    with its sidebar, its recents, its search, and the folder they were in this
    morning.

    Only from loopback. The dialog opens wherever this process runs, so served
    to another machine it would raise a window nobody is sitting at and hold the
    request until it timed out.
    """
    host = request.client.host if request.client else ""
    if host not in ("127.0.0.1", "::1", "localhost"):
        raise HTTPException(
            400, "the native folder chooser only works when the authoring tool "
                 "runs on the machine you are sitting at; use the in-app browser")
    try:
        return {"ticket": nativepick.start_choose(kind, prompt)}
    except nativepick.PickerUnavailable as exc:
        raise HTTPException(400, str(exc)) from exc


@app.get("/v1/fs/choose-folder/{ticket}", tags=["contract"])
def choose_folder_result(ticket: str) -> dict:
    """Collect the answer to a chooser opened earlier.

    status is pending, done, cancelled or unavailable. Only "done" carries a
    path, and only "unavailable" means the in-app browser should take over —
    pending emphatically does not, which is the distinction that was missing
    when the fallback appeared on top of a working dialog.
    """
    outcome = nativepick.poll_choose_folder(ticket)
    if outcome is None:
        raise HTTPException(404, "no such folder chooser; it may already have "
                                 "been collected")
    return outcome


@app.post("/v1/drafts/{name}/write", tags=["contract"])
def write_contract(name: str, payload: WriteContractIn) -> dict:
    """Write the contract to a file, which is the artifact artio-run executes.

    Rendering produced YAML on screen and nothing else, so the authoring tool
    could not produce the thing it exists to produce — the contract had to be
    copied off the screen by hand, and a file nobody wrote cannot be committed
    to version control either.

    An invalid contract is not written. A file that artio-run will refuse is
    worse than no file: it looks like a finished pipeline and fails at the
    moment somebody depends on it.
    """
    draft = DRAFTS.get(name)
    if draft is None:
        raise HTTPException(404, f"no draft {name!r}")
    try:
        doc = render(draft)
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc

    result = validate(doc)
    if not result.get("ok", False):
        raise HTTPException(
            400, {"error": "the contract does not validate, so it was not written",
                  "validation": result})

    target = pathlib.Path(payload.path).expanduser()
    if target.is_dir() or not target.suffix:
        target = target / f"{name}.yaml"
    if target.suffix not in (".yaml", ".yml"):
        raise HTTPException(
            400, f"{target} is not a .yaml or .yml file. Refusing to write a "
                 f"contract over something that is not one.")
    # Writing is the sharpest end of the path surface: unconfined, a request
    # could create or overwrite any .yaml the process can reach, with parent
    # directories created on the way. The write lands inside the same roots
    # browse reads from.
    try:
        target = ensure_within_roots(target)
    except BrowseError as exc:
        raise HTTPException(400, str(exc)) from exc

    existed = target.exists()
    if existed and not payload.overwrite:
        raise HTTPException(409, f"{target} exists and overwrite is false")

    body = to_yaml(doc)
    try:
        target.parent.mkdir(parents=True, exist_ok=True)
        # Written whole, through a temporary file in the same directory, so a
        # reader never sees half a contract and a failure leaves the previous
        # one intact.
        fd, tmp = tempfile.mkstemp(dir=target.parent, prefix=f".{target.name}-")
        with os.fdopen(fd, "w") as f:
            f.write(body)
        os.replace(tmp, target)
    except OSError as exc:
        raise HTTPException(400, f"cannot write {target}: {exc}") from exc

    return {
        "name": name,
        "path": str(target),
        "bytes": len(body.encode()),
        "sha256": hashlib.sha256(body.encode()).hexdigest(),
        "replaced": existed,
    }


class RemoteIn(BaseModel):
    provider: str = Field(default="github", description="github | bitbucket")
    repo: str = Field(description="owner/name, or workspace/repo")
    branch: str = "main"
    directory: str = "contracts"
    token_env: str = Field(
        default="GITHUB_TOKEN",
        description="Name of an environment variable holding the access "
                    "token. The token itself never touches disk.")
    token_file: str = Field(
        default="",
        description="Or a file on the machine running this API that holds the "
                    "token. Read when publishing; never copied anywhere.")
    username: str = ""
    api_base: str = ""


class PublishIn(BaseModel):
    mode: str = Field(default="pr", description="push | pr")
    message: str = ""
    branch: str = ""


@app.get("/v1/remote", tags=["contract"])
def get_remote() -> dict:
    """Where contracts are published, and whether the token is actually there.

    The token is not returned because it is not held: token_env names an
    environment variable and this reports whether that variable is set in the
    process the API runs in, the same way a connection reports env-missing.
    """
    r = REMOTE.get()
    if r is None:
        return {"configured": False}
    return {"configured": True, "provider": r.provider, "repo": r.repo,
            "branch": r.branch, "directory": r.directory,
            "token_env": r.token_env, "token_file": r.token_file,
            "username": r.username,
            "api_base": r.api_base,
            "credential": "resolved" if r.token() else "env-missing",
            "credential_note": "" if r.token() else r.where()}


@app.put("/v1/remote", tags=["contract"])
def put_remote(payload: RemoteIn) -> dict:
    r = remotes.Remote(**payload.model_dump())
    problems = r.problems()
    if problems:
        raise HTTPException(400, {"error": "the remote is not usable",
                                  "problems": problems})
    REMOTE.set(r)
    return get_remote()


@app.delete("/v1/remote", status_code=204, tags=["contract"])
def delete_remote() -> None:
    REMOTE.clear()


@app.post("/v1/drafts/{name}/publish", tags=["contract"])
def publish_contract(name: str, payload: PublishIn, request: Request) -> dict:
    """Put the contract in the repository, as a commit or a pull request.

    Rendered and validated here rather than uploading a file from disk: what
    lands in version control is then the contract this draft describes, not
    whatever an older save left in a folder. An invalid one is not published,
    for the same reason it is not written — it looks like a finished pipeline
    and fails when somebody depends on it.
    """
    r = REMOTE.get()
    if r is None:
        raise HTTPException(400, "no remote is configured")
    draft = DRAFTS.get(name)
    if draft is None:
        raise HTTPException(404, f"no draft {name!r}")
    # Stamped before rendering, so the document that reaches the
    # repository carries the provenance rather than a copy of it, and
    # taken from the session for the same reason accepted_by is.
    who, how = artio_auth.acting_identity(request)
    draft = replace(
        draft,
        committed_by=who or None,
        committed_at=datetime.now(timezone.utc).isoformat(timespec="seconds"),
        committed_auth=how,
    )
    DRAFTS.put(draft)
    try:
        doc = render(draft)
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc

    result = validate(doc)
    if not result.get("ok", False):
        raise HTTPException(
            400, {"error": "the contract does not validate, so it was not "
                           "published", "validation": result})

    message = payload.message.strip() or f"Contract {name}"
    try:
        out = remotes.publish(r, f"{name}.yaml", to_yaml(doc),
                              mode=payload.mode, message=message,
                              branch=payload.branch)
    except remotes.RemoteError as exc:
        raise HTTPException(400, str(exc)) from exc
    return {"name": name, "repo": r.repo, "provider": r.provider, **out}


# ── onboarding a schema ───────────────────────────────────────────────────────
#
# Every table in a schema proposed at once — columns, classification, keys,
# delta and load — and then confirmed table by table. See onboard.py for what
# is proposed from what. The proposing runs in a thread because a schema of a
# hundred tables is a hundred samples and a hundred classifier passes; the
# screen polls the record and shows tables as they arrive.

ONBOARDINGS = onboard.OnboardingStore(state_file().parent / "onboardings")
ONBOARDINGS.recover_interrupted()


class OnboardingIn(BaseModel):
    connection: str
    schema_: str = Field(alias="schema", description="The schema whose tables to onboard.")
    tables: list[str] = Field(
        default_factory=list,
        description="Qualified names to onboard. Empty means every table in the schema.")
    regions: list[str] = Field(default_factory=list)
    catalog: str | None = Field(default=None, description="The catalog every table is written through.")
    namespace: str = Field(default="raw", description="The namespace in that catalog.")
    name_prefix: str = Field(
        default="", pattern=r"^([a-z0-9][a-z0-9-]*)?$",
        description="Prefixed to each pipeline's name: lower-case letters, digits and hyphens, "
                    "because the name becomes a file name and an Orchestra job id.")
    landed_prefix: str | None = Field(
        default=None, description="Where each table's files land; <prefix>/<table>/ per table. "
                                  "Empty leaves it to the catalog's landing location.")
    vault: str = "vault-prod"
    subject_type: str = Field(
        default="subject", description="What an encrypted column's subject is: customer, patient …")
    schedule: str | None = Field(
        default=None, description="A cron for every job this registers in Orchestra, in UTC. "
                                  "Empty: run on request only.")
    max_rows: int = Field(default=200, ge=1, le=5000)
    threshold: float = Field(default=0.4, ge=0.0, le=1.0)

    model_config = {"populate_by_name": True}


def _onboard_run(oid: str, payload: OnboardingIn) -> None:
    try:
        _onboard_tables(oid, payload)
    except Exception as exc:  # the record must not sit at "proposing" forever
        def failed(cur, exc=exc):
            cur.status, cur.detail = "failed", f"{type(exc).__name__}: {exc}"
        ONBOARDINGS.update(oid, failed)


def _onboard_tables(oid: str, payload: OnboardingIn) -> None:
    ob = ONBOARDINGS.get(oid)
    conn = CONNECTIONS.get(ob.connection)
    defaults = ob.defaults

    def finish(status: str, detail: str | None = None) -> None:
        # Under the store's lock: reviews are saved while this thread runs.
        def done(cur):
            cur.status = status
            if detail is not None:
                cur.detail = detail
        ONBOARDINGS.update(oid, done)

    try:
        listed = [t for t in list_tables(conn) if t.get("kind", "table") == "table"
                  and (t.get("schema") or "").lower() == ob.schema.lower()]
    except SampleError as exc:
        return finish("failed", str(exc))
    wanted = {w.lower() for w in payload.tables}
    if wanted:
        listed = [t for t in listed if t["qualified"].lower() in wanted]
    if not listed:
        return finish("failed", f"no tables in schema {ob.schema!r} that this account can read")

    try:
        # The schema as the catalog spells it: the tables were matched to the
        # one asked for without regard to case, and the catalog's key query
        # matches exactly, so "Public" would find no keys on any table.
        keys = describe_keys(conn, listed[0].get("schema") or ob.schema)
        keys_detail = None
    except SampleError as exc:
        keys, keys_detail = None, str(exc)

    def start(cur):
        cur.keys_available = keys is not None
        cur.detail = keys_detail and f"Keys could not be read, so none are proposed: {keys_detail}"
        cur.tables = [{"table": t["qualified"], "status": "proposing",
                       "name": onboard.draft_name(defaults.get("name_prefix", ""), t["qualified"]),
                       "dest_table": onboard.dest_table(defaults.get("namespace", ""), t["qualified"])}
                      for t in listed]
    ONBOARDINGS.update(oid, start)

    clf = _classifier(",".join(sorted(r.upper() for r in ob.regions)))
    for t in listed:
        q = t["qualified"]
        try:
            src = _resolve_job_source(JobSource(connection=ob.connection, source_table=q))
            sample = fetch_sample(src, payload.max_rows)
            proposals = ([p.to_dict() for p in clf.classify_table(sample.rows, threshold=payload.threshold)]
                         if sample.rows else [])
            warnings = list(sample.warnings)
            if not sample.rows:
                warnings.append("The table is empty, so nothing was classified: review every column by name.")
            rec = onboard.propose_table(
                q, [f.to_dict() for f in sample.fields], proposals,
                # A table the catalog did not answer for is unknown, which is
                # not the same as declaring no key.
                None if keys is None else keys.get(q),
                defaults, sample.row_count, warnings, licence.state().licensed, sample.rows)
        except HTTPException as exc:
            rec = onboard.failed_table(q, defaults, str(exc.detail))
        except Exception as exc:  # one table's failure is that table's, not the schema's
            rec = onboard.failed_table(q, defaults, f"{type(exc).__name__}: {exc}")

        def put(t_, rec=rec):
            t_.clear(); t_.update(rec)
        try:
            ONBOARDINGS.update_table(oid, q, put)
        except KeyError:
            pass
    finish("ready")


@app.post("/v1/onboardings", tags=["onboarding"], status_code=202)
def start_onboarding(payload: OnboardingIn, request: Request) -> dict:
    """Propose every table in a schema. Returns at once; poll the record."""
    conn = CONNECTIONS.get(payload.connection)
    if conn is None:
        raise HTTPException(404, f"no connection {payload.connection!r}")
    if not sourceref.is_database(conn.kind):
        raise HTTPException(400, f"{payload.connection!r} is a {conn.kind} source; it has files, not a schema")
    who, _ = artio_auth.acting_identity(request)
    ob = onboard.Onboarding(
        id=onboard.new_id(), connection=payload.connection, schema=payload.schema_,
        regions=payload.regions, created_at=onboard._now(), created_by=who or None,
        defaults={"catalog": payload.catalog, "namespace": payload.namespace,
                  "name_prefix": payload.name_prefix, "landed_prefix": payload.landed_prefix,
                  "vault": payload.vault, "subject_type": payload.subject_type,
                  "schedule": payload.schedule})
    ONBOARDINGS.put(ob)
    import threading
    threading.Thread(target=_onboard_run, args=(ob.id, payload), daemon=True,
                     name=f"onboard-{ob.id}").start()
    return ob.summary()


@app.get("/v1/onboardings", tags=["onboarding"])
def list_onboardings() -> list[dict]:
    return [o.summary() for o in ONBOARDINGS.all()]


@app.get("/v1/onboardings/{oid}", tags=["onboarding"])
def get_onboarding(oid: str) -> dict:
    ob = ONBOARDINGS.get(oid)
    if ob is None:
        raise HTTPException(404, f"no onboarding {oid!r}")
    from dataclasses import asdict as _asdict
    out = _asdict(ob)
    out["summary"] = ob.summary()
    for t in out["tables"]:
        if t.get("status") not in (None, "proposing", "failed"):
            t["blocking"] = onboard.blocking(t)
    return out


@app.delete("/v1/onboardings/{oid}", tags=["onboarding"], status_code=204)
def delete_onboarding(oid: str) -> None:
    """Forget the review. Drafts it generated stay; they are drafts like any other."""
    if not ONBOARDINGS.delete(oid):
        raise HTTPException(404, f"no onboarding {oid!r}")


class TableReviewIn(BaseModel):
    keys: list[str] = Field(default_factory=list)
    delta: str | None = None
    load_mode: Literal["upsert", "append", "snapshot"] | None = None
    columns: list[dict] | None = Field(
        default=None, description="The table's tokenization columns as the reviewer "
                                  "decided them; omitted keeps the current ones.")
    acknowledge_downgrade: list[str] = Field(
        default_factory=list,
        description="PCI columns protected by FPE whose downgrade the caller acknowledges, "
                    "recorded in the session's name.")
    confirm: bool = Field(
        default=False, description="Confirm the table as it stands after this edit.")


@app.put("/v1/onboardings/{oid}/tables/{table}", tags=["onboarding"])
def review_table(oid: str, table: str, payload: TableReviewIn, request: Request) -> dict:
    """Record a reviewer's keys, delta, load and classification, and confirm.

    Who confirmed is the session's identity, never a field: the claim a
    generated contract carries is that a person looked at this table.
    """
    who, how = artio_auth.acting_identity(request)
    problems: list[str] = []

    def edit(t: dict) -> None:
        if t.get("status") in (None, "proposing"):
            raise ValueError(f"{table} is still being proposed")
        if t.get("status") == "failed":
            raise ValueError(f"{table} could not be read: {t.get('error')}")
        onboard.apply_review(t, payload.keys, payload.delta, payload.load_mode, payload.columns)
        if payload.acknowledge_downgrade:
            if not who:
                raise ValueError("an acknowledgement needs an identity, and this session has none")
            onboard.acknowledge(t, payload.acknowledge_downgrade, who)
        if payload.confirm:
            problems.extend(onboard.blocking(t))
            if problems:
                return
            t["status"] = "confirmed"
            t["confirmed_by"], t["confirmed_at"], t["confirmed_auth"] = who or None, onboard._now(), how

    try:
        ob = ONBOARDINGS.update_table(oid, table, edit)
    except KeyError:
        raise HTTPException(404, f"no table {table!r} in onboarding {oid!r}")
    except ValueError as exc:
        raise HTTPException(400, str(exc)) from exc
    if ob is None:
        raise HTTPException(404, f"no onboarding {oid!r}")
    if problems:
        raise HTTPException(400, f"{table} cannot be confirmed yet: {'; '.join(problems)}")
    t = next(x for x in ob.tables if x["table"] == table)
    t["blocking"] = onboard.blocking(t)
    return t


class GenerateIn(BaseModel):
    tables: list[str] = Field(
        default_factory=list, description="Which confirmed tables. Empty means all of them.")
    write_to: str | None = Field(
        default=None, description="A directory to write every valid contract into as <name>.yaml.")


@app.post("/v1/onboardings/{oid}/generate", tags=["onboarding"])
def generate_onboarding(oid: str, payload: GenerateIn) -> dict:
    """Turn confirmed tables into drafts, render and validate each, and
    optionally write the valid ones. An unconfirmed table is never generated."""
    ob = ONBOARDINGS.get(oid)
    if ob is None:
        raise HTTPException(404, f"no onboarding {oid!r}")
    wanted = set(payload.tables)
    results = []
    for t in ob.tables:
        if wanted and t["table"] not in wanted:
            continue
        if t.get("status") not in ("confirmed", "generated"):
            if wanted:
                results.append({"table": t["table"], "ok": False,
                                "error": "not confirmed"})
            continue
        existing = DRAFTS.get(t["name"])
        # The same table onboarded again (a new review of the same source)
        # replaces its own pipeline's draft; a different pipeline's is never
        # overwritten by a name that happens to match.
        same_source = (existing is not None and existing.connection == ob.connection
                       and (existing.source_table or "").lower() == t["table"].lower())
        if existing is not None and not same_source and not (t.get("generated") or {}).get("draft") == t["name"]:
            results.append({"table": t["table"], "name": t["name"], "ok": False,
                            "error": f"a draft named {t['name']!r} already exists and was not "
                                     f"made by this onboarding; set a name prefix"})
            continue
        try:
            data = DraftIn(**onboard.draft_fields(t, ob.defaults, ob.connection)).model_dump()
        except Exception as exc:
            results.append({"table": t["table"], "name": t["name"], "ok": False, "error": str(exc)})
            continue
        data["updated_at"] = onboard._now()
        # The classification was accepted when the table was confirmed, by the
        # person who confirmed it — not by whoever pressed Generate.
        if data["tokenization_columns"]:
            data["accepted_by"] = t.get("confirmed_by")
            data["accepted_at"] = t.get("confirmed_at")
            data["accepted_auth"] = t.get("confirmed_auth")
        DRAFTS.put(Draft(**data))
        try:
            rendered = render_contract(t["name"])
        except HTTPException as exc:  # this table's failure, not the request's
            results.append({"table": t["table"], "name": t["name"], "ok": False,
                            "error": str(exc.detail)})
            continue
        res = {"table": t["table"], "name": t["name"],
               "ok": bool(rendered["validation"].get("ok")),
               "validation": rendered["validation"], "warnings": rendered["warnings"]}
        if payload.write_to and res["ok"]:
            try:
                res["written"] = write_contract(t["name"], WriteContractIn(path=payload.write_to))
            except HTTPException as exc:
                res["ok"], res["error"] = False, str(exc.detail)
        results.append(res)

        def mark(t_, res=res):
            # A review saved since this table was read reopened it: what was
            # generated is not what is now there to confirm.
            if t_.get("status") not in ("confirmed", "generated"):
                return
            t_["status"] = "generated"
            t_["generated"] = {"draft": t_["name"], "at": onboard._now(), "ok": res["ok"],
                               "written": (res.get("written") or {}).get("path")}
        ONBOARDINGS.update_table(oid, t["table"], mark)
    return {"id": oid, "results": results,
            "generated": sum(1 for r in results if r.get("ok")),
            "failed": sum(1 for r in results if not r.get("ok"))}


class TablesIn(BaseModel):
    tables: list[str] = Field(default_factory=list, description="Which tables. Empty means all that qualify.")


@app.get("/v1/orchestra", tags=["onboarding"])
def orchestra_state() -> dict:
    """Whether generated pipelines can be handed to Artio Orchestra here."""
    c = orchestra.config()
    return {"configured": not c["missing"], "missing": c["missing"], "url": c["url"] or None,
            "project": c["project"] or None, "environment": c["environment"] or None}


@app.post("/v1/onboardings/{oid}/register", tags=["onboarding"])
def register_onboarding(oid: str, payload: TablesIn, request: Request) -> dict:
    """Make each generated, valid pipeline an Orchestra job.

    The contract registered is rendered again from the draft at this moment and
    validated, so what Orchestra runs is what was confirmed — not a file some
    earlier generate left behind.
    """
    cfg = orchestra.config()
    if cfg["missing"]:
        raise HTTPException(400, f"Artio Orchestra is not configured for this API: set {', '.join(cfg['missing'])}")
    ob = ONBOARDINGS.get(oid)
    if ob is None:
        raise HTTPException(404, f"no onboarding {oid!r}")
    wanted = set(payload.tables)
    results = []
    for t in ob.tables:
        if wanted and t["table"] not in wanted:
            continue
        if t.get("status") != "generated" or not (t.get("generated") or {}).get("ok"):
            if wanted:
                results.append({"table": t["table"], "ok": False, "error": "not generated, or not valid"})
            continue
        try:
            rendered = render_contract(t["name"])
            if not rendered["validation"].get("ok"):
                raise orchestra.OrchestraError(f"the contract no longer validates: {rendered['validation']}")
            dec = t["decision"]
            reg = orchestra.register(
                cfg, t["name"], rendered["yaml"], dataset=t["dest_table"], columns=dec["columns"],
                incremental=dec["load_mode"] in ("upsert", "append") and bool(dec["delta"]),
                confirmed_by=t.get("confirmed_by"),
                description=f"Ingest: {t['table']} -> {t['dest_table']} ({dec['load_mode']})",
                cron=ob.defaults.get("schedule"))
            res = {"table": t["table"], "ok": True, **reg}
        except (orchestra.OrchestraError, HTTPException) as exc:
            res = {"table": t["table"], "ok": False,
                   "error": str(getattr(exc, "detail", exc))}
        results.append(res)
        if res["ok"]:
            def mark(t_, res=res):
                t_["registered"] = {"job_id": res["job_id"], "at": onboard._now(),
                                    "incremental": res["incremental"], "schedule": res["schedule"],
                                    "contract": res["contract"], "revision": res.get("revision")}
            ONBOARDINGS.update_table(oid, t["table"], mark)
    return {"id": oid, "results": results,
            "registered": sum(1 for r in results if r["ok"]),
            "failed": sum(1 for r in results if not r["ok"])}


@app.post("/v1/onboardings/{oid}/run", tags=["onboarding"])
def run_onboarding(oid: str, payload: TablesIn, request: Request) -> dict:
    """Ask Orchestra to run each registered pipeline now."""
    cfg = orchestra.config()
    if cfg["missing"]:
        raise HTTPException(400, f"Artio Orchestra is not configured for this API: set {', '.join(cfg['missing'])}")
    ob = ONBOARDINGS.get(oid)
    if ob is None:
        raise HTTPException(404, f"no onboarding {oid!r}")
    who, _ = artio_auth.acting_identity(request)
    wanted = set(payload.tables)
    results = []
    for t in ob.tables:
        if (wanted and t["table"] not in wanted) or not t.get("registered"):
            continue
        try:
            results.append({"table": t["table"], "ok": True, **orchestra.run(cfg, t["name"], who)})
        except orchestra.OrchestraError as exc:
            results.append({"table": t["table"], "ok": False, "error": str(exc)})
    return {"id": oid, "results": results, "requested": sum(1 for r in results if r["ok"])}


@app.get("/v1/onboardings/{oid}/runs", tags=["onboarding"])
def onboarding_runs(oid: str) -> dict:
    """Each registered pipeline's latest Orchestra run and the rows it read.

    The rows are that run's own (matched on artio-run's run id); a run with no
    matching manifest here has rows null and rows_note saying so, never an
    earlier run's count."""
    cfg = orchestra.config()
    ob = ONBOARDINGS.get(oid)
    if ob is None:
        raise HTTPException(404, f"no onboarding {oid!r}")
    if cfg["missing"]:
        return {"id": oid, "configured": False, "runs": {}}
    names = {t["name"]: t["table"] for t in ob.tables if t.get("registered")}
    try:
        latest = orchestra.latest_runs(cfg, list(names))
    except orchestra.OrchestraError as exc:
        raise HTTPException(502, str(exc)) from exc
    return {"id": oid, "configured": True,
            "runs": {names[n]: r for n, r in latest.items()}}


@app.get("/v1/licence", tags=["classification"])
def licence_state() -> dict:
    """Whether `vault-token` can be offered at all.

    §8.1: the vault is the paid tier and activates when a licensed endpoint is
    configured. The UI asks this to decide whether a PCI column can be given the
    mode its class implies, or has to be downgraded loudly (§4.4).
    """
    return licence.state().to_dict()


class AcknowledgeIn(BaseModel):
    column: str = Field(description="the PCI column being protected by FPE instead")
    acknowledged_by: str = Field(description="who is accepting that it is not descoped")


@app.post("/v1/drafts/{name}/acknowledge-downgrade", tags=["classification"])
def acknowledge_downgrade(name: str, payload: AcknowledgeIn) -> dict:
    """Record that someone accepted an unlicensed PCI column being given FPE.

    §4.4 asks for "a deliberate act, recorded with identity and timestamp" —
    "not a dismissible toast, not a banner that scrolls away". So it is its own
    endpoint rather than a few more fields riding along with a draft save: a
    save is something the UI does constantly, and an acknowledgement that can
    happen as a side effect of one is not an acknowledgement.

    The timestamp is stamped here rather than accepted from the client, for the
    same reason `updated_at` is: it is evidence, and evidence a caller can
    choose the value of is not evidence.
    """
    draft = DRAFTS.get(name)
    if draft is None:
        raise HTTPException(404, f"no draft {name!r}")
    who = payload.acknowledged_by.strip()
    if not who:
        raise HTTPException(
            400, "acknowledged_by is required: §6.3's evidence rests on a person "
                 "declaring this, and a downgrade nobody acknowledged is not a "
                 "declaration")

    for col in draft.tokenization_columns:
        if col.get("name") != payload.column:
            continue
        if not licence.needs_downgrade(col):
            raise HTTPException(
                400,
                f"{payload.column!r} is {col.get('class')!r}/{col.get('mode')!r}; "
                f"only a pci column protected by fpe is a downgrade")
        col["downgraded_from"] = licence.DOWNGRADE_FROM
        col["downgrade_reason"] = licence.DOWNGRADE_REASON
        col["descoping"] = licence.DOWNGRADE_DESCOPING
        col["acknowledged_by"] = who
        col["acknowledged_at"] = datetime.now(timezone.utc).strftime(
            "%Y-%m-%dT%H:%M:%SZ")
        DRAFTS.put(draft)
        return {"name": name, "column": payload.column, "acknowledged": col}

    raise HTTPException(404, f"draft {name!r} has no tokenization column "
                             f"{payload.column!r}")


@app.get("/v1/health", tags=["ops"])
def health() -> dict:
    return {"status": "ok", "entities_mapped": len(ENTITY_CLASS), "proxy": EGRESS_PROXY}


# ── the authoring UI, when this process is the one serving it ────────────────
#
# Set ARTIO_UI_DIST to a built UI and this API serves it from the same origin
# and the same port. Off by default: in development the UI runs on Vite's dev
# server with hot reload and proxies /v1 here, which is a better loop than
# rebuilding to see a change, and in a Kubernetes deployment the UI is usually
# a separate object behind the same ingress.
#
# It exists for the case between those two — one container, one port, nothing
# to configure — which is what deploy/quickstart uses and what a single-node
# install wants. Artio Orchestra's ARTIO_ORCHESTRA_CONSOLE_DIST is the same idea.
#
# Mounted last so it cannot shadow /v1: FastAPI matches in order, and a mount
# at "/" registered earlier would swallow every API path.
#
# The assets sit behind the same auth gate as everything else. Under
# ARTIO_AUTH=basic that is the intended flow — the browser is challenged and
# prompts. Under oidc an unauthenticated visitor gets the 401 telling them to
# begin at /v1/auth/login rather than a redirect, which is worth improving
# when somebody deploys it that way.
_ui_dist = os.environ.get("ARTIO_UI_DIST", "").strip()
if _ui_dist:
    if not pathlib.Path(_ui_dist).is_dir():
        raise RuntimeError(
            f"ARTIO_UI_DIST={_ui_dist!r} is not a directory. It should point at "
            "a built UI (artio-ingest-ui/dist), or be unset to serve the API alone.")
    from starlette.exceptions import HTTPException as StarletteHTTPException
    from starlette.staticfiles import StaticFiles

    class _SinglePageApp(StaticFiles):
        """StaticFiles that falls back to index.html for unknown paths.

        html=True is not enough, and the difference is worth stating because
        it is the single most common way a single-page app is deployed
        wrongly. html=True serves index.html when the path is a *directory*;
        an unknown path still 404s. But /pipelines is a route the browser
        owns rather than a file on disk, so a reload or a shared deep link
        would return nothing — the app works right up until somebody presses
        F5, which is exactly when nobody is watching.

        A 404 for a path under /assets is still a 404: a missing bundle
        should say so rather than return HTML that the browser then fails to
        parse as JavaScript, which is a much worse error to debug.
        """

        async def get_response(self, path, scope):
            try:
                return await super().get_response(path, scope)
            except StarletteHTTPException as exc:
                if exc.status_code != 404 or path.startswith("assets/"):
                    raise

                return await super().get_response("index.html", scope)

    app.mount("/", _SinglePageApp(directory=_ui_dist, html=True), name="ui")
