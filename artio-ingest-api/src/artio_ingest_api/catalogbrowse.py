"""Reading a catalog, through the loader that writes to it.

Same rule as the source side: the component that talks to a catalog in anger
answers questions about it. The authoring API had its own small REST client for
this — enough to fetch one table's schema — and a second implementation of the
same question eventually gives a second answer. artio-load is asked instead, so
what the UI shows and what the run will find are the same thing by construction.
"""
from __future__ import annotations

import json
import pathlib
import shutil
import subprocess

from . import secretenv, secretref


class CatalogError(RuntimeError):
    """The catalog could not answer. Often a permission rather than a fault."""


def _binary() -> str:
    found = shutil.which("artio-load") or str(
        pathlib.Path.home() / ".artio" / "bin" / "artio-load")
    if not pathlib.Path(found).is_file():
        raise CatalogError(
            "artio-load is not on PATH. It owns catalog access; asking a "
            "different client here would show something the run does not see. "
            "Build it: cd artio-load && go build -o ~/.artio/bin/artio-load "
            "./cmd/artio-load")
    return found


def browse_catalog(cat, namespace: str | None = None,
                   table: str | None = None) -> dict:
    """Namespaces, or a namespace's tables, or one table's columns."""
    if not cat.uri:
        raise CatalogError(f"catalog {cat.name!r} has no address")

    cmd = [_binary(), "catalog",
           "-catalog-provider", cat.provider, "-catalog-uri", cat.uri]
    if table:
        cmd += ["-table", table]
    elif namespace:
        cmd += ["-namespace", namespace]

    secrets: dict[str, str] = {}
    if getattr(cat, "entry", None) is not None:
        from .catalogs import entry_props
        secrets["PUSHPARQ_CATALOG_PROPS"] = entry_props(cat)
    elif cat.props_ref:
        # Resolved here — env:, vault:, file:, whatever the reference names —
        # and handed over as the loader's own PUSHPARQ_CATALOG_PROPS_FILE, so
        # the value stays out of the command line, out of any process listing
        # and out of the child's environment. A catalog whose warehouse lives
        # in its properties (BigLake) cannot be browsed without them.
        value = secretref.resolve(cat.props_ref)
        if value:
            secrets["PUSHPARQ_CATALOG_PROPS"] = value

    try:
        with secretenv.child_env(secrets) as env:
            out = subprocess.run(cmd, capture_output=True, text=True,
                                 timeout=90, check=True, env=env)
    except subprocess.CalledProcessError as exc:
        raise CatalogError(
            (exc.stderr or exc.stdout).strip()[:300] or "catalog call failed") from exc
    except subprocess.TimeoutExpired as exc:
        raise CatalogError("the catalog did not answer within 90s") from exc

    try:
        payload = json.loads(out.stdout or "{}")
    except json.JSONDecodeError as exc:
        raise CatalogError(f"unreadable catalog reply: {exc}") from exc

    return {
        "ok": True,
        "detail": payload.get("detail"),
        "namespaces": payload.get("namespaces", []),
        "tables": payload.get("tables", []),
        "columns": payload.get("columns", []),
        "exists": payload.get("exists"),
    }
