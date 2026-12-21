"""Credential references, the way the engine reads them.

A connection, catalog or remote holds a reference — env:NAME, file:/path,
vault:<mount>/data/<path>#<key>, awssm:<name>#<key>, azkv:<vault>/<secret>
— and never a value. This module parses them, reports what an operator
should be told about each (resolved, missing, deferred to the engine), and
resolves the ones this authoring tool can: env, file and Vault, which is
what sampling a schema needs. The cloud secret managers are resolved by
artio-run at run time, in the environment that holds the cloud identity;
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

from . import egressproxy, secretenv
from .endpoints import check_artio_endpoint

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
        # env:NAME is NAME_FILE by default, the variable only when opted in
        # (secretenv); a refused variable is "unresolvable", and resolve()
        # carries the reason.
        try:
            return "resolved" if secretenv.get(ref.path) else "env-missing"
        except secretenv.SecretError:
            return "unresolvable"
    if ref.scheme == "file":
        # Confinement is part of the answer, or the page would say "resolved"
        # for a path the run will refuse. "unresolvable" rather than a new
        # state so existing readers keep working; resolve() carries the reason.
        try:
            confined = within_secret_roots(ref.path)
        except ValueError:
            return "unresolvable"
        return "resolved" if confined.is_file() else "file-missing"
    if ref.scheme == "vault":
        if not os.environ.get("VAULT_ADDR"):
            return "deferred"
        try:
            return "resolved" if resolve(raw) else "unresolvable"
        except Exception:  # noqa: BLE001 - the state is the point
            return "unresolvable"
    return "deferred"



# ── HTTP that does not follow its nose ────────────────────────────────────────

class _NoRedirects(urllib.request.HTTPRedirectHandler):
    """Refuse a redirect rather than follow it.

    CPython's redirect handler copies the request headers onto the redirected
    request, so a 302 from the Vault address sends X-Vault-Token to whatever
    host the response names. The same is true of the git token in remotes.py.

    The estate already decided this is unacceptable and fixed it — the
    2026-09-09 assessment records redirects being refused by the Artio Keyring
    clients, the tokenization client, the Artio Custody gateway and the Artio Custody
    file tokenize/export clients. Those are all Go. The Python side was not
    part of that sweep, which is the only reason it still followed them.
    """

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise urllib.error.HTTPError(
            req.full_url, code,
            "refusing a {} redirect to {}: a credential travels on this "
            "request and a redirect would carry it to another host".format(
                code, newurl),
            headers, fp)


def opener(context=None):
    """A urlopen that refuses redirects, for every call that carries a secret.

    Proxies are egressproxy's: HTTPS_PROXY/NO_PROXY honoured, the host-local
    destinations always direct, a malformed variable refused."""
    handlers = [_NoRedirects()]
    if context is not None:
        handlers.append(urllib.request.HTTPSHandler(context=context))

    return egressproxy.opener(*handlers)


# ── where a file: reference may point ─────────────────────────────────────────

SECRET_ROOTS_ENV = "ARTIO_SECRET_FILE_ROOTS"

# The places a deployment actually mounts credentials. Kubernetes projects
# service-account tokens and mounted Secrets under /run/secrets and
# /var/run/secrets; ~/.artio is this tool's own directory on a workstation,
# which the local user owns anyway.
DEFAULT_SECRET_ROOTS = ("/run/secrets", "/var/run/secrets", "~/.artio")


def secret_roots() -> list[pathlib.Path]:
    configured = os.environ.get(SECRET_ROOTS_ENV, "")
    named = [r for r in configured.split(os.pathsep) if r.strip()] or list(DEFAULT_SECRET_ROOTS)

    return [pathlib.Path(r).expanduser().resolve() for r in named]


def within_secret_roots(target: str) -> pathlib.Path:
    """Resolve target and require it to be somewhere credentials are kept.

    A file: reference used to read anything the process could. That was
    survivable when the whole API was unauthenticated on loopback and is not
    now that settings belong to an administrator: an API administrator is not
    meant to be a host operator, and in a pod the difference between those two
    is /var/run/secrets/kubernetes.io/serviceaccount/token — the cluster's own
    identity.

    Deliberately *not* browse.ensure_within_roots, though the shape is
    identical. Those roots are where a person may browse for pipeline files;
    these are where the deployment mounted credentials, and on a cluster they
    are never the same directory. Sharing one list would mean either refusing
    every Kubernetes secret mount or widening the browse boundary to include
    the service-account token, and the second is worse than what this fixes.

    Resolved before the check, so a symlink is judged by where it lands.
    """
    resolved = pathlib.Path(target).expanduser().resolve()
    roots = secret_roots()
    for root in roots:
        try:
            resolved.relative_to(root)
            return resolved
        except ValueError:
            continue
    raise ValueError(
        "file reference {} is outside the directories credentials are read "
        "from ({}). Mount the secret into one of them, or name another with "
        "{}".format(resolved, ", ".join(str(r) for r in roots), SECRET_ROOTS_ENV))


def resolve(raw: str) -> str | None:
    """The value, for the schemes this tool resolves; None for the rest."""
    ref = parse(raw)
    if ref is None:
        raise ValueError(f"{raw!r} is not a credential reference")
    if ref.scheme == "env":
        return secretenv.get(ref.path)
    if ref.scheme == "file":
        try:
            confined = within_secret_roots(ref.path)
        except ValueError:
            raise
        try:
            return confined.read_text().strip() or None
        except OSError:
            return None
    if ref.scheme == "vault":
        return _vault(ref)
    return None


# ------------------------------------------------------------------ vault --

def _refuse_skip_verify() -> None:
    """The Vault's certificate and name are always verified. Vault's own
    clients read VAULT_SKIP_VERIFY=true as "do not check them", so a true
    value is refused rather than silently ignored; false or unset is fine,
    and a value that is not a boolean (Go's strconv.ParseBool) is refused
    rather than guessed at."""
    raw = (os.environ.get("VAULT_SKIP_VERIFY") or "").strip()
    if not raw or raw in ("0", "f", "F", "false", "FALSE", "False"):
        return
    if raw in ("1", "t", "T", "true", "TRUE", "True"):
        raise ValueError(
            "VAULT_SKIP_VERIFY=true is refused: Artio always verifies the Vault's "
            "certificate and name. Set VAULT_CACERT to the CA that signed it, and "
            "unset VAULT_SKIP_VERIFY")
    raise ValueError(f"VAULT_SKIP_VERIFY={raw!r} is not a boolean (use true or false)")


def _vault(ref: Ref) -> str | None:
    addr = (os.environ.get("VAULT_ADDR") or "").rstrip("/")
    if not addr:
        return None
    check_artio_endpoint("VAULT_ADDR", addr)
    _refuse_skip_verify()
    ctx = None
    if os.environ.get("VAULT_CACERT"):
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
    # The token and the secret_id from their _FILE form; the plain
    # variables only under ARTIO_ALLOW_ENV_SECRETS=1 (secretenv).
    token = secretenv.get("VAULT_TOKEN")
    if token:
        return token
    role_id, secret_id = os.environ.get("VAULT_ROLE_ID"), secretenv.get("VAULT_SECRET_ID")
    if role_id and secret_id:
        auth = _vault_call(addr, "POST", "/v1/auth/approle/login", None,
                           {"role_id": role_id, "secret_id": secret_id}, ctx)
        return (auth or {}).get("auth", {}).get("client_token") or ""
    raise ValueError("no Vault credentials: set VAULT_TOKEN_FILE, or VAULT_ROLE_ID and VAULT_SECRET_ID_FILE")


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
        with opener(ctx).open(req, timeout=10) as resp:  # noqa: S310
            return json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return None
        raise ValueError(f"vault answered {exc.code} for {path}") from exc
