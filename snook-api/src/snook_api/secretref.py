"""Credential references, the way the engine reads them.

A connection, catalog or remote holds a reference — env:NAME, file:/path,
vault:<mount>/data/<path>#<key>, awssm:<name>#<key>, azkv:<vault>/<secret>
— and never a value. This module parses them, reports what an operator
should be told about each (resolved, missing, deferred to the engine), and
resolves the ones this authoring tool can: env, file and Vault, which is
what sampling a schema needs. The cloud secret managers are resolved by
snook-run at run time, in the environment that holds the cloud identity;
this tool reports them as deferred rather than pretending to check.
"""
from __future__ import annotations

import json
import os
import pathlib
import ssl
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass

SCHEMES = ("env", "file", "vault", "awssm", "azkv")


@dataclass(frozen=True)
class Ref:
    scheme: str
    path: str
    key: str
    raw: str


def parse(raw: str | None) -> Ref | None:
    """A Ref, or None when the string is not a reference."""
    if not raw:
        return None
    raw = raw.strip()
    scheme, sep, rest = raw.partition(":")
    if not sep or scheme not in SCHEMES or not rest:
        return None
    path, _, key = rest.partition("#")
    return Ref(scheme, path, key, raw) if path else None


def is_ref(raw: str | None) -> bool:
    return parse(raw) is not None


def require_ref(raw: str | None, field: str) -> None:
    """Raise if a credential field holds something other than a reference."""
    if raw and not is_ref(raw):
        raise ValueError(
            f"{field} must be a credential reference (one of "
            f"{', '.join(s + ':' for s in SCHEMES)}), not a value; the value "
            f"belongs in the environment or a secrets backend")


def state(raw: str | None) -> str:
    """What to tell the operator: resolved, env-missing, file-missing,
    deferred (a backend the engine resolves), unresolvable, or missing."""
    ref = parse(raw)
    if ref is None:
        return "missing" if not raw else "invalid"
    if ref.scheme == "env":
        return "resolved" if os.environ.get(ref.path) else "env-missing"
    if ref.scheme == "file":
        return "resolved" if pathlib.Path(ref.path).expanduser().is_file() else "file-missing"
    if ref.scheme == "vault":
        if not os.environ.get("VAULT_ADDR"):
            return "deferred"
        try:
            return "resolved" if resolve(raw) else "unresolvable"
        except Exception:  # noqa: BLE001 - the state is the point
            return "unresolvable"
    return "deferred"


def resolve(raw: str) -> str | None:
    """The value, for the schemes this tool resolves; None for the rest."""
    ref = parse(raw)
    if ref is None:
        raise ValueError(f"{raw!r} is not a credential reference")
    if ref.scheme == "env":
        return os.environ.get(ref.path) or None
    if ref.scheme == "file":
        try:
            return pathlib.Path(ref.path).expanduser().read_text().strip() or None
        except OSError:
            return None
    if ref.scheme == "vault":
        return _vault(ref)
    return None


# ------------------------------------------------------------------ vault --

def _vault(ref: Ref) -> str | None:
    addr = (os.environ.get("VAULT_ADDR") or "").rstrip("/")
    if not addr:
        return None
    ctx = None
    if os.environ.get("VAULT_SKIP_VERIFY"):
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
    elif os.environ.get("VAULT_CACERT"):
        ctx = ssl.create_default_context(cafile=os.environ["VAULT_CACERT"])
    token = _vault_token(addr, ctx)
    path = ref.path.strip("/")
    if "/data/" not in f"/{path}/":
        mount, _, rest = path.partition("/")
        path = f"{mount}/data/{rest}"
    data = _vault_call(addr, "GET", f"/v1/{path}", token, None, ctx)
    fields = ((data or {}).get("data") or {}).get("data") or {}
    if ref.key:
        return fields.get(ref.key)
    if len(fields) == 1:
        return next(iter(fields.values()))
    return fields.get("value")


def _vault_token(addr: str, ctx) -> str:
    if os.environ.get("VAULT_TOKEN"):
        return os.environ["VAULT_TOKEN"]
    role_id, secret_id = os.environ.get("VAULT_ROLE_ID"), os.environ.get("VAULT_SECRET_ID")
    if not secret_id and os.environ.get("VAULT_SECRET_ID_FILE"):
        secret_id = pathlib.Path(os.environ["VAULT_SECRET_ID_FILE"]).read_text().strip()
    if role_id and secret_id:
        auth = _vault_call(addr, "POST", "/v1/auth/approle/login", None,
                           {"role_id": role_id, "secret_id": secret_id}, ctx)
        return (auth or {}).get("auth", {}).get("client_token") or ""
    raise ValueError("no Vault credentials: set VAULT_TOKEN or VAULT_ROLE_ID and VAULT_SECRET_ID")


def _vault_call(addr: str, method: str, path: str, token: str | None, body, ctx):
    req = urllib.request.Request(addr + path, method=method,
                                 data=json.dumps(body).encode() if body is not None else None)
    if token:
        req.add_header("X-Vault-Token", token)
    if os.environ.get("VAULT_NAMESPACE"):
        req.add_header("X-Vault-Namespace", os.environ["VAULT_NAMESPACE"])
    if body is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=10, context=ctx) as resp:  # noqa: S310
            return json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return None
        raise ValueError(f"vault answered {exc.code} for {path}") from exc
