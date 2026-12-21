"""Where pipelines land, held once.

The same split as the source side, applied to the destination. A catalog is an
endpoint plus the credentials to reach it: shared by every pipeline that writes
through it, rotated on its own schedule, and not a property of any one job. The
table is the job's own choice.

Keeping them together meant the address was copied onto every draft — 244 of
them describing essentially one catalog. That is not only redundant, it drifts:
four drafts here carry `http://localhost:8181/catalog` while 236 carry
`http://localhost:8181`, which is the same catalog spelled two ways because
nothing held the spelling in one place.

Old drafts keep working. A draft carrying its own catalog_uri still uses it; the
named catalog is consulted only when the draft does not answer for itself.
"""
from __future__ import annotations

import json
import os

from . import secretref
import pathlib
from dataclasses import asdict, dataclass, field

from .store import state_dir

# Which catalogs are addressed over HTTP, and so need a URL rather than a
# region or a metastore address. Mirrors the contract validator.
HTTP_PROVIDERS = ("rest", "polaris", "unity")
PROVIDERS = ("rest", "polaris", "unity", "glue", "biglake", "hive", "sql", "path")


@dataclass
class Catalog:
    """An endpoint many pipelines write through."""
    name: str
    provider: str = "rest"
    uri: str = ""
    # A reference, never a value — the same rule the source DSN follows. The
    # props may carry a token or a warehouse credential.
    props_ref: str | None = None
    # Where append lands files before they are committed. It belongs to the
    # storage behind the catalog, not to any one pipeline, and every job
    # writing through this catalog would otherwise repeat it.
    landed_prefix: str | None = None
    environment: str = "dev"
    # "environment" when the catalog comes from the deployment's catalogs
    # file (ARTIO_CATALOGS_FILE) rather than from this tool's own registry.
    # A contract then names it and says nothing about where it is.
    source: str = "registered"
    entry: dict | None = None

    def to_dict(self) -> dict:
        d = asdict(self)
        d.pop("entry", None)
        d["credential"] = credential_state(self)
        if self.entry is not None:
            d["also"] = list(self.entry.get("also") or [])
        return d


def credential_state(c: Catalog) -> str:
    """Whether the catalog's properties can actually be resolved right now."""
    if c.entry is not None:
        refs = list((c.entry.get("propertiesRef") or {}).values())
        if not refs:
            return "not-required"
        states = {secretref.state(r) for r in refs}
        return "resolved" if states == {"resolved"} else sorted(states - {"resolved"})[0]
    if not c.props_ref:
        return "not-required"
    return secretref.state(c.props_ref)


# ------------------------------------------------- the environment's catalogs --
#
# A deployment says where its lakes are once, in a catalogs file: the format
# artio-etl reads with --catalogs-file and artio-run with -catalogs-file. Each
# entry is a name a contract can use (destination.catalog: bank-lake), so the
# same contract lands on a laptop or in three clouds by which file the
# environment holds. This tool lists them, browses them, and writes the name.

CATALOGS_FILE_ENV = "ARTIO_CATALOGS_FILE"


def _entry_uri(kind: str, entry: dict) -> str:
    props = entry.get("properties") or {}
    uri = (props.get("uri") or "").strip()
    if uri:
        return uri
    if kind == "glue" and props.get("glue.region"):
        return "glue://" + props["glue.region"].strip()
    if kind == "biglake":
        return "https://biglake.googleapis.com/iceberg/v1/restcatalog"
    return ""


def _entry_landing(entry: dict) -> str | None:
    landing = (entry.get("landing") or "").strip().rstrip("/")
    if landing:
        return landing
    w = (entry.get("warehouse") or "").strip().rstrip("/")
    if w.startswith(("s3://", "s3a://", "gs://", "abfss://", "file://")):
        return w + "/landed"
    return None


# The catalogs file is Artio's own configuration and is read strictly, as
# artio-run and artio-etl read it: an unknown key, or a value outside the
# ones listed, is refused with the entry and the key named. The lists are
# docs/CONFIG-FILES.md's, kept as data in docs/config-keys.json
# (tests/test_config_keys.py).
CATALOG_ENTRY_KEYS = ("kind", "warehouse", "access", "properties", "propertiesRef",
                      "landing", "also", "egress")
CATALOG_ACCESS = ("read", "readwrite")
CATALOG_EGRESS = ("protected", "permitted")
REST_TLS_SKIP_VERIFY = "rest.tls.skip-verify"


class CatalogsFileError(Exception):
    """The environment's catalogs file cannot be read as it stands."""


def check_catalog_entry(name: str, entry: object) -> None:
    """Refuse a catalogs-file entry with a key or value the schema lacks."""
    where = f"catalogs entry {name!r}"
    if not isinstance(entry, dict):
        raise CatalogsFileError(f"{where} is not an object")
    for key in sorted(entry):
        if key not in CATALOG_ENTRY_KEYS:
            raise CatalogsFileError(
                f"{where}: unknown key {key!r} (accepted: {', '.join(CATALOG_ENTRY_KEYS)})")
    for key in ("kind", "warehouse", "access", "landing", "egress"):
        if key in entry and not isinstance(entry[key], str):
            raise CatalogsFileError(f"{where}: {key} is a string")
    for key in ("properties", "propertiesRef"):
        value = entry.get(key)
        if value is not None and not (isinstance(value, dict)
                                      and all(isinstance(v, str) for v in value.values())):
            raise CatalogsFileError(f"{where}: {key} is an object of strings")
    also = entry.get("also")
    if also is not None and not (isinstance(also, list) and all(isinstance(a, str) for a in also)):
        raise CatalogsFileError(f"{where}: also is a list of catalog names")
    if entry.get("access", "") not in ("",) + CATALOG_ACCESS:
        raise CatalogsFileError(f"{where}: access {entry['access']!r} (read|readwrite)")
    if entry.get("egress", "") not in ("",) + CATALOG_EGRESS:
        raise CatalogsFileError(f"{where}: egress {entry['egress']!r} (protected|permitted)")
    props = entry.get("properties") or {}
    if REST_TLS_SKIP_VERIFY in props and props[REST_TLS_SKIP_VERIFY].strip().lower() not in ("true", "false"):
        raise CatalogsFileError(
            f"{where}: {REST_TLS_SKIP_VERIFY} is {props[REST_TLS_SKIP_VERIFY]!r}; it is true or false")
    if REST_TLS_SKIP_VERIFY in (entry.get("propertiesRef") or {}):
        raise CatalogsFileError(
            f"{where}: {REST_TLS_SKIP_VERIFY} is a setting, not a secret: give it in properties, "
            "where a run can see and record it")


def environment_catalogs() -> dict[str, Catalog]:
    """The catalogs the deployment's catalogs file defines, by name.

    A file that is named and cannot be read, or holds a key the schema does
    not have, is an error: an environment's lakes are never quietly empty.
    """
    path = os.environ.get(CATALOGS_FILE_ENV, "").strip()
    if not path:
        return {}
    try:
        raw = json.loads(pathlib.Path(path).read_text() or "{}")
    except (OSError, json.JSONDecodeError) as exc:
        raise CatalogsFileError(f"catalogs file {path}: {exc}") from exc
    if not isinstance(raw, dict):
        raise CatalogsFileError(f"catalogs file {path}: not an object of catalogs by name")
    env = pathlib.Path(path).stem
    out: dict[str, Catalog] = {}
    for name, entry in raw.items():
        try:
            check_catalog_entry(name, entry)
        except CatalogsFileError as exc:
            raise CatalogsFileError(f"catalogs file {path}: {exc}") from None
        kind = (entry.get("kind") or "rest").strip()
        out[name] = Catalog(name=name, provider=kind, uri=_entry_uri(kind, entry),
                            landed_prefix=_entry_landing(entry), environment=env,
                            source="environment", entry=entry)
    return out


def entry_props(c: Catalog) -> str:
    """An environment catalog's properties as the loader takes them (JSON)."""
    entry = c.entry or {}
    props = {k: v for k, v in (entry.get("properties") or {}).items() if k != "uri"}
    for k, ref in (entry.get("propertiesRef") or {}).items():
        value = secretref.resolve(ref)
        if value:
            props[k] = value
    if entry.get("warehouse") and "warehouse" not in props:
        props["warehouse"] = entry["warehouse"]
    return json.dumps(props)


def catalog_file() -> pathlib.Path:
    return state_dir() / "catalogs.json"


@dataclass
class CatalogStore:
    """Catalogs on disk. No credentials here, only the reference to them."""
    path: pathlib.Path = field(default_factory=catalog_file)
    _items: dict[str, Catalog] = field(default_factory=dict)

    def __post_init__(self) -> None:
        self.load()

    def load(self) -> None:
        if not self.path.is_file():
            return
        try:
            raw = json.loads(self.path.read_text() or "{}")
        except (json.JSONDecodeError, OSError):
            # A corrupt file must not stop the tool starting; catalogs are
            # re-creatable and refusing to boot over them is the worse failure.
            return
        for item in raw.get("catalogs", []):
            try:
                self._items[item["name"]] = Catalog(**item)
            except TypeError:
                continue

    def save(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        doc = {
            "_note": "Catalog definitions only. Credentials are NEVER stored "
                     "here — use props_ref to name an environment variable, the "
                     "way contracts use dsn_ref.",
            "catalogs": [asdict(c) for c in sorted(self._items.values(),
                                                   key=lambda c: c.name)],
        }
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps(doc, indent=2))
        tmp.replace(self.path)

    def all(self) -> list[Catalog]:
        # The environment's catalogs first: they are what a contract written
        # here should name, and one of the same name shadows a registered one.
        items = {**self._items, **environment_catalogs()}
        return sorted(items.values(), key=lambda c: (c.source != "environment", c.name))

    def get(self, name: str) -> Catalog | None:
        return environment_catalogs().get(name) or self._items.get(name)

    def put(self, c: Catalog) -> Catalog:
        if c.name in environment_catalogs():
            raise ValueError(f"catalog {c.name!r} is the environment's, defined in its catalogs file; change it there")
        self._items[c.name] = c
        self.save()
        return c

    def delete(self, name: str) -> bool:
        if name in environment_catalogs():
            raise ValueError(f"catalog {name!r} is the environment's, defined in its catalogs file; remove it there")
        if name in self._items:
            del self._items[name]
            self.save()
            return True
        return False


def resolve(draft, store: CatalogStore | None = None) -> Catalog:
    """The catalog this job writes through.

    The job's own values win, as they do on the source side, so a draft written
    before catalogs existed keeps landing exactly where it did.
    """
    d = draft if isinstance(draft, dict) else draft.to_dict()
    named = None
    if d.get("catalog"):
        named = (store or CatalogStore()).get(d["catalog"])
    if named is not None and named.source == "environment":
        # Wholly the environment's: a draft's old endpoint must not leak back
        # into a contract that only names its catalog.
        return named

    def pick(job_key, cat_attr, default=None):
        # A named catalog wins over the job's own provider and endpoint: those
        # came from the document the draft was opened from, and a draft that
        # has since picked a different catalog must land there, not where it
        # used to. The job's own values still carry a draft that names no
        # catalog — one written before catalogs existed — where it always went.
        # The landed prefix stays the job's: it is per pipeline, not per catalog.
        if named is not None and job_key != "landed_prefix":
            v = getattr(named, cat_attr, None)
            if v:
                return v
        v = d.get(job_key)
        if v:
            return v
        if named is not None:
            v = getattr(named, cat_attr, None)
            if v:
                return v
        return default

    return Catalog(
        name=d.get("catalog") or "",
        provider=pick("catalog_provider", "provider", "rest"),
        uri=pick("catalog_uri", "uri", "") or "",
        props_ref=pick("catalog_props_ref", "props_ref"),
        landed_prefix=pick("landed_prefix", "landed_prefix"),
        environment=getattr(named, "environment", "dev") if named else "dev",
    )
