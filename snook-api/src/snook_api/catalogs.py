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

    def to_dict(self) -> dict:
        d = asdict(self)
        d["credential"] = credential_state(self)
        return d


def credential_state(c: Catalog) -> str:
    """Whether the catalog's properties can actually be resolved right now."""
    if not c.props_ref:
        return "not-required"
    return secretref.state(c.props_ref)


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
        return sorted(self._items.values(), key=lambda c: c.name)

    def get(self, name: str) -> Catalog | None:
        return self._items.get(name)

    def put(self, c: Catalog) -> Catalog:
        self._items[c.name] = c
        self.save()
        return c

    def delete(self, name: str) -> bool:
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
