"""Publishing a contract to GitHub or Bitbucket.

A contract's home is a repository. Writing it to a folder is enough when the
author and the runner share a machine; deploying it anywhere else means it has
to arrive in version control, and copying a file out of a local folder into a
clone by hand is the step where the deployed contract stops matching the
authored one.

Two ways to land it, because two things happen in real teams: push commits it
straight to the branch, and pull request opens one for somebody to read. A
platform that only offered push would be unusable anywhere the branch is
protected, which is everywhere that matters.

**No credential is stored here.** The same rule catalogs and connections
follow: the settings name an environment variable and the token is read from
the environment at the moment it is used. A personal access token in a JSON
file under a home directory is a credential nobody remembers leaving there.

The provider REST APIs are used rather than a git clone. There is no working
copy to keep, nothing to leave dirty on failure, and it works from a server
with no git installed and no SSH key.
"""
from __future__ import annotations

import base64
import json

from . import secretenv, secretref
import pathlib
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import asdict, dataclass, field

from .store import state_dir

PROVIDERS = ("github", "bitbucket")
TIMEOUT = 30


@dataclass
class Remote:
    """Where contracts are published, and what to call the credential."""
    provider: str = "github"
    repo: str = ""                 # owner/name, or workspace/repo
    branch: str = "main"           # a push commits here; a PR targets it
    directory: str = "contracts"   # folder within the repository
    token_env: str = "GITHUB_TOKEN"
    token_file: str = ""           # or a file on this machine holding it
    token_ref: str = ""            # or any credential reference the engine
                                   # knows: vault:..., file:..., env:...
    username: str = ""             # Bitbucket app passwords are basic auth
    api_base: str = ""             # for GitHub Enterprise / Bitbucket Server

    def problems(self) -> list[str]:
        out = []
        if self.provider not in PROVIDERS:
            out.append(f"provider must be one of {', '.join(PROVIDERS)}")
        if len(self.repo.strip("/").split("/")) != 2:
            out.append("repository must be owner/name (GitHub) or "
                       "workspace/repo (Bitbucket)")
        if not self.branch:
            out.append("a branch is required")
        if not self.token_env and not self.token_file and not self.token_ref:
            out.append("point at the token: an environment variable, a "
                       "file on the machine running this API, or a reference")
        if self.token_ref and not secretref.is_ref(self.token_ref):
            out.append("token_ref must be a credential reference, not the token")
        return out

    def token(self) -> str | None:
        """Read it where the author said it lives, at the moment it is used.

        A variable first: an authoring tool started from a shell that exports
        one should use it rather than a stale file. Otherwise a path, which is
        where a token usually already is on somebody's own machine — what gh
        and the password managers write.

        The variable is read as every Artio secret is (secretenv): from the
        owner-only file token_env + "_FILE" names, and from the plain
        variable only under ARTIO_ALLOW_ENV_SECRETS=1. A refusal reads as no
        token here; where() says why.
        """
        if self.token_ref:
            try:
                value = secretref.resolve(self.token_ref)
            except ValueError:
                value = None
            if value:
                return value.strip() or None
        if self.token_env:
            try:
                value = secretenv.get(self.token_env)
            except secretenv.SecretError:
                value = None
            if value:
                return value.strip() or None
        if self.token_file:
            try:
                return (pathlib.Path(self.token_file).expanduser()
                        .read_text().strip() or None)
            except OSError:
                return None
        return None

    def where(self) -> str:
        """What to tell somebody whose token is not there."""
        if self.token_env:
            try:
                secretenv.get(self.token_env)
            except secretenv.SecretError as exc:
                return str(exc)
        if self.token_env and self.token_file:
            return (f"${self.token_env} is not set and {self.token_file} "
                    f"could not be read")
        if self.token_env:
            return f"${self.token_env} is not set"
        return f"{self.token_file} could not be read"

    def base(self) -> str:
        if self.api_base:
            return self.api_base.rstrip("/")
        return ("https://api.github.com" if self.provider == "github"
                else "https://api.bitbucket.org")


def remote_file() -> pathlib.Path:
    return state_dir() / "remote.json"


@dataclass
class RemoteStore:
    """The publishing target on disk. No credentials — only its name."""
    path: pathlib.Path = field(default_factory=remote_file)
    _remote: Remote | None = None

    def __post_init__(self) -> None:
        self.load()

    def load(self) -> None:
        if not self.path.is_file():
            return
        try:
            raw = json.loads(self.path.read_text() or "{}")
        except (json.JSONDecodeError, OSError):
            # A corrupt file must not stop the tool starting; this is
            # re-enterable settings, not data somebody authored.
            return
        item = raw.get("remote")
        if not isinstance(item, dict):
            return
        item.pop("token", None)   # never was written; never read back either
        try:
            self._remote = Remote(**item)
        except TypeError:
            return

    def get(self) -> Remote | None:
        return self._remote

    def set(self, remote: Remote) -> None:
        self._remote = remote
        self.path.parent.mkdir(parents=True, exist_ok=True)
        doc = {
            "_note": "Where contracts are published. The token is NEVER stored "
                     "here — token_env names an environment variable, the way "
                     "connections use dsn_env.",
            "remote": asdict(remote),
        }
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps(doc, indent=2) + "\n")
        tmp.replace(self.path)

    def clear(self) -> None:
        self._remote = None
        self.path.unlink(missing_ok=True)


# ---- talking to the host -------------------------------------------------

class RemoteError(Exception):
    """The host refused. Carries what it said, never what was sent."""


def _headers(remote: Remote, token: str) -> dict[str, str]:
    if remote.provider == "bitbucket" and remote.username:
        pair = base64.b64encode(
            f"{remote.username}:{token}".encode()).decode()
        auth = f"Basic {pair}"
    else:
        auth = f"Bearer {token}"
    return {"Authorization": auth, "Accept": "application/json",
            "User-Agent": "artio-ingest-api"}


def _call(remote: Remote, token: str, method: str, url: str,
          body: dict | None = None, form: dict | None = None) -> tuple[int, dict]:
    """One request. Returns (status, decoded body) and never raises on 404.

    404 is an answer here — "the file is not there yet" is how a first publish
    differs from an update — so it is returned rather than thrown.
    """
    data, headers = None, _headers(remote, token)
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    elif form is not None:
        data = urllib.parse.urlencode(form).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded"

    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        # No redirects: this request carries the git token, and CPython's
        # redirect handler copies request headers onto the redirected request.
        # See secretref.opener.
        with secretref.opener().open(req, timeout=TIMEOUT) as res:
            raw = res.read().decode() or "{}"
            return res.status, (json.loads(raw) if raw.strip() else {})
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode(errors="replace")
        try:
            payload = json.loads(raw) if raw.strip() else {}
        except json.JSONDecodeError:
            payload = {"message": raw[:400]}
        if exc.code == 404:
            return 404, payload
        raise RemoteError(_said(exc.code, payload, url)) from exc
    except urllib.error.URLError as exc:
        raise RemoteError(f"cannot reach {urllib.parse.urlsplit(url).netloc}: "
                          f"{exc.reason}") from exc
    except json.JSONDecodeError as exc:
        raise RemoteError(f"{urllib.parse.urlsplit(url).netloc} did not answer "
                          f"with JSON") from exc


def _said(code: int, payload: dict, url: str) -> str:
    """What the host said, in the words it used."""
    host = urllib.parse.urlsplit(url).netloc
    # GitHub says {"message": ...}; Bitbucket says {"error": {"message": ...}}.
    err = payload.get("error")
    msg = payload.get("message")
    if not msg and isinstance(err, dict):
        msg = err.get("message")
    if not msg and isinstance(err, str):
        msg = err
    msg = msg or "no reason given"
    errors = payload.get("errors")
    if isinstance(errors, list) and errors:
        detail = errors[0]
        if isinstance(detail, dict) and detail.get("message"):
            msg = f"{msg}: {detail['message']}"
    if code in (401, 403):
        return (f"{host} refused the token ({code}): {msg}. Check the "
                f"environment variable names a token with write access to "
                f"this repository.")
    return f"{host} refused ({code}): {msg}"


# ---- publishing ----------------------------------------------------------

def publish(remote: Remote, filename: str, content: str, *, mode: str,
            message: str, branch: str = "") -> dict:
    """Put one contract in the repository. mode is "push" or "pr"."""
    token = remote.token()
    if not token:
        raise RemoteError(
            f"{remote.where()} on the machine this API runs on, so there is no "
            f"token to publish with.")
    if mode not in ("push", "pr"):
        raise RemoteError(f"mode must be push or pr, not {mode!r}")

    path = "/".join(p for p in (remote.directory.strip("/"), filename) if p)
    target = branch.strip() or (remote.branch if mode == "push"
                                else f"contract/{pathlib.Path(filename).stem}")
    if mode == "push" and target != remote.branch:
        # A push to a branch nobody asked for is a lost commit.
        target = remote.branch

    fn = _github if remote.provider == "github" else _bitbucket
    return fn(remote, token, path, content, mode, message, target)


def _github(remote: Remote, token: str, path: str, content: str, mode: str,
            message: str, target: str) -> dict:
    api = f"{remote.base()}/repos/{remote.repo.strip('/')}"
    quoted = urllib.parse.quote(path)

    if target != remote.branch:
        status, ref = _call(remote, token, "GET",
                            f"{api}/git/ref/heads/"
                            f"{urllib.parse.quote(remote.branch)}")
        if status == 404:
            raise RemoteError(
                f"branch {remote.branch!r} does not exist in {remote.repo}")
        head = ref.get("object", {}).get("sha")
        try:
            _call(remote, token, "POST", f"{api}/git/refs",
                  {"ref": f"refs/heads/{target}", "sha": head})
        except RemoteError as exc:
            # Already there is fine — a second publish onto the same branch is
            # the normal way somebody fixes a review comment.
            if "already exists" not in str(exc).lower():
                raise

    # An update needs the blob it replaces; a first publish must not send one.
    status, existing = _call(
        remote, token, "GET",
        f"{api}/contents/{quoted}?ref={urllib.parse.quote(target)}")
    body = {"message": message,
            "content": base64.b64encode(content.encode()).decode(),
            "branch": target}
    if status == 200 and isinstance(existing, dict) and existing.get("sha"):
        body["sha"] = existing["sha"]
    _, put = _call(remote, token, "PUT", f"{api}/contents/{quoted}", body)

    out = {"path": path, "branch": target, "mode": mode,
           "replaced": status == 200,
           "commit": (put.get("commit") or {}).get("html_url", ""),
           "url": (put.get("content") or {}).get("html_url", "")}
    if mode == "pr":
        out["pull_request"] = _github_pr(remote, token, api, target, message)
    return out


def _github_pr(remote: Remote, token: str, api: str, head: str,
               title: str) -> str:
    try:
        _, pr = _call(remote, token, "POST", f"{api}/pulls",
                      {"title": title, "head": head, "base": remote.branch,
                       "body": "Opened by the Artio Ingest authoring tool."})
        return pr.get("html_url", "")
    except RemoteError as exc:
        if "already exists" not in str(exc).lower():
            raise
        # One is already open for this branch: return that one rather than
        # reporting a failure for work that did land. If even the lookup
        # fails, the commit is still pushed — say nothing about the PR rather
        # than calling a successful publish an error.
        owner = remote.repo.strip("/").split("/")[0]
        try:
            _, open_prs = _call(
                remote, token, "GET",
                f"{api}/pulls?head={urllib.parse.quote(f'{owner}:{head}')}"
                f"&state=open")
        except RemoteError:
            return ""
        if isinstance(open_prs, list) and open_prs:
            return open_prs[0].get("html_url", "")
        return ""


def _bitbucket(remote: Remote, token: str, path: str, content: str, mode: str,
               message: str, target: str) -> dict:
    api = f"{remote.base()}/2.0/repositories/{remote.repo.strip('/')}"

    if target != remote.branch:
        status, base = _call(remote, token, "GET",
                             f"{api}/refs/branches/"
                             f"{urllib.parse.quote(remote.branch)}")
        if status == 404:
            raise RemoteError(
                f"branch {remote.branch!r} does not exist in {remote.repo}")
        try:
            _call(remote, token, "POST", f"{api}/refs/branches",
                  {"name": target,
                   "target": {"hash": base.get("target", {}).get("hash")}})
        except RemoteError as exc:
            if "already exists" not in str(exc).lower():
                raise

    # Bitbucket takes the file as a form field named by its path, and answers
    # 201 with an empty body — there is no commit URL to report.
    _call(remote, token, "POST", f"{api}/src",
          form={"message": message, "branch": target, path: content})

    web = f"https://bitbucket.org/{remote.repo.strip('/')}"
    out = {"path": path, "branch": target, "mode": mode, "replaced": None,
           "commit": "",
           "url": f"{web}/src/{urllib.parse.quote(target)}/"
                  f"{urllib.parse.quote(path)}"}
    if mode == "pr":
        out["pull_request"] = _bitbucket_pr(remote, token, api, target, message)
    return out


def _bitbucket_pr(remote: Remote, token: str, api: str, source: str,
                  title: str) -> str:
    try:
        _, pr = _call(remote, token, "POST", f"{api}/pullrequests",
                      {"title": title,
                       "source": {"branch": {"name": source}},
                       "destination": {"branch": {"name": remote.branch}},
                       "description": "Opened by the Artio Ingest authoring tool."})
        return (pr.get("links", {}).get("html", {}).get("href", ""))
    except RemoteError as exc:
        if "already" not in str(exc).lower():
            raise
        try:
            _, open_prs = _call(
                remote, token, "GET",
                f"{api}/pullrequests?q="
                f"{urllib.parse.quote(f'source.branch.name=\"{source}\"')}")
        except RemoteError:
            return ""
        values = open_prs.get("values") if isinstance(open_prs, dict) else None
        if values:
            return values[0].get("links", {}).get("html", {}).get("href", "")
        return ""
