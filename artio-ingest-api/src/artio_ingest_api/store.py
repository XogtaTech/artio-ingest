"""Local persistence for connections.

Connections survive an API restart. Credentials do not get written to disk.

# Why not just save the DSN

The obvious implementation writes the connection dict to a JSON file and is done.
That file then contains `postgresql://user:password@host/db` in plaintext, sitting
in a home directory, surviving backups, and readable by anything running as that
user. For a tool whose whole subject is protecting sensitive data, that is a poor
first impression and a genuine exposure.

The platform already has the answer and uses it everywhere else: the job contract
carries `dsn_ref`, `auth_ref` and `props_ref` — *references* resolved at run time,
never literals. `contract.go` refuses a SQL source that has no `dsn_ref`. This
store follows the same rule.

So a persisted connection carries **`dsn_env`**: the name of an environment
variable holding the DSN. The name is not a secret; the value never touches disk.

A literal `dsn` is still accepted, because typing one is how anybody actually
tries a tool for the first time. It is kept in memory for the life of the process
and deliberately *not* written. After a restart the connection is still there —
its shape, its table, its environment — and it reports that a credential is
needed. That is a better failure than a working connection whose password is in
a file the operator forgot about.
"""

from __future__ import annotations

import json
import os
import pathlib
import tempfile
from dataclasses import asdict

from . import secretref, sourceref
from .sources import Connection

# Fields that may be written. `dsn` is absent from this list on purpose, and the
# test suite asserts it stays absent.
PERSISTED_FIELDS = (
    "name", "kind", "environment", "table", "query", "path",
    "copybook", "code_page", "dsn_env", "dsn_ref",
    # An address, not a credential — the same call catalogs.py makes about a
    # catalog URI. Leaving it out meant a stream connection came back from disk
    # without the one thing it carries.
    "brokers",
    # A connector's settings: host, user, schema, tls. Addresses and
    # switches, never a credential (create_connection refuses one).
    "options",
)


def state_dir() -> pathlib.Path:
    """Where connections live. Override with ARTIO_STATE_DIR."""
    root = os.environ.get("ARTIO_STATE_DIR")
    return pathlib.Path(root) if root else pathlib.Path.home() / ".artio"


def state_file() -> pathlib.Path:
    return state_dir() / "connections.json"


class ConnectionStore:
    """Connections in memory, backed by a JSON file.

    In-memory holds the full object including any runtime-only DSN; the file
    holds only what PERSISTED_FIELDS allows.
    """

    def __init__(self, path: pathlib.Path | None = None):
        self.path = path or state_file()
        self._conns: dict[str, Connection] = {}
        self.load()

    # ---- persistence -----------------------------------------------------

    def load(self) -> None:
        if not self.path.is_file():
            return
        try:
            raw = json.loads(self.path.read_text() or "{}")
        except (json.JSONDecodeError, OSError):
            # A corrupt state file must not stop the tool starting. Connections
            # are re-creatable; refusing to boot over them is the worse failure.
            return
        for entry in raw.get("connections", []):
            try:
                conn = Connection(**{k: v for k, v in entry.items()
                                     if k in PERSISTED_FIELDS})
            except TypeError:
                continue  # written by a newer version; skip rather than crash
            self._conns[conn.name] = conn

    def save(self) -> None:
        d = self.path.parent
        d.mkdir(parents=True, exist_ok=True)
        # nosemgrep: python.lang.security.audit.insecure-file-permissions.insecure-file-permissions -- false positive: sets 0700 (owner-only) on the connections file's directory
        os.chmod(d, 0o700)

        payload = {
            "_note": ("Connection definitions only. Credentials are NEVER stored "
                      "here — use dsn_env to name an environment variable holding "
                      "the DSN, the way contracts use dsn_ref."),
            "connections": [
                {k: v for k, v in asdict(c).items()
                 if k in PERSISTED_FIELDS and v not in (None, "")}
                for c in self._conns.values()
            ],
        }

        # Write-and-rename: a crash mid-write leaves the previous file intact
        # rather than a truncated one that load() would then silently discard.
        fd, tmp = tempfile.mkstemp(dir=d, prefix=".connections-", suffix=".json")
        try:
            with os.fdopen(fd, "w") as f:
                json.dump(payload, f, indent=2)
                f.write("\n")
            os.chmod(tmp, 0o600)
            os.replace(tmp, self.path)
        except BaseException:
            pathlib.Path(tmp).unlink(missing_ok=True)
            raise

    # ---- access ----------------------------------------------------------

    def put(self, conn: Connection) -> Connection:
        self._conns[conn.name] = conn
        self.save()
        return conn

    def get(self, name: str) -> Connection | None:
        return self._conns.get(name)

    def delete(self, name: str) -> bool:
        if name not in self._conns:
            return False
        del self._conns[name]
        self.save()
        return True

    def all(self) -> list[Connection]:
        return list(self._conns.values())


def resolve_dsn(conn: Connection) -> str | None:
    """The DSN for a connection, from memory or the environment.

    A literal dsn set this session wins, because someone typed it deliberately.
    Otherwise the named environment variable is read. Neither path stores
    anything.
    """
    if conn.dsn:
        return conn.dsn
    if conn.dsn_ref:
        return secretref.resolve(conn.dsn_ref)
    if conn.dsn_env:
        # dsn_env names a secret, read as env:NAME is (secretenv).
        return secretref.resolve("env:" + conn.dsn_env)
    return None


def credential_state(conn: Connection) -> str:
    """What a UI should tell the operator about this connection's credential."""
    if conn.kind not in ("postgres", "mysql", "mariadb", "sqlserver", "oracle",
                         "db2", "sybase", "sqlite") and not sourceref.is_connector(conn.kind):
        return "not-required"
    if conn.dsn:
        return "runtime"          # in memory, will not survive a restart
    if conn.dsn_ref:
        return secretref.state(conn.dsn_ref)
    if conn.dsn_env:
        return secretref.state("env:" + conn.dsn_env)
    return "missing"
