"""Server-side directory browsing, for picking a contract file.

# Why the server browses and not the browser

A browser's file picker hands back file *contents*, never a path — deliberately,
so a page cannot learn anything about the filesystem. But the API reads contracts
by path: it must resolve `source.data`, hash the copybook, hand the path to
artio-run. A contract uploaded as bytes would arrive detached from the location
everything else in it refers to.

So the server lists directories and the UI navigates them. That is the honest
shape for a tool whose reader is the server.

# Which means this needs a boundary

An unrestricted filesystem endpoint is a file-disclosure API. It binds
localhost and this is a dev-phase tool, but "it's local" is how that reasoning
always starts, and the port is still a port.

Browsing is therefore confined to explicit roots — the home directory and the
working directory by default, overridable with ARTIO_BROWSE_ROOTS. Symlinks are
resolved before the check, so a link pointing outside a root does not walk out of
it. Only directories and YAML files are listed: this exists to find a contract,
not to enumerate someone's disk.
"""

from __future__ import annotations

import os
import pathlib
from collections.abc import Iterator

import yaml

# Files worth offering. A contract is YAML; nothing else here is useful, and
# listing everything would make this a file browser rather than a file picker.
CONTRACT_SUFFIXES = {".yaml", ".yml"}

# Directories that are never interesting and are frequently enormous.
SKIP_DIRS = {
    ".git", "node_modules", "__pycache__", ".venv", "venv", ".mypy_cache",
    ".pytest_cache", "dist", "build", ".idea", ".vscode", "Library",
    ".Trash", ".cache", "go", ".gradle", ".m2",
}

MAX_ENTRIES = 400

# What a search for contracts looks at, per directory it starts from.
MAX_FOUND = 200
MAX_WALKED = 5000


class BrowseError(ValueError):
    pass


def roots() -> list[pathlib.Path]:
    configured = os.environ.get("ARTIO_BROWSE_ROOTS")
    if configured:
        return [pathlib.Path(r).expanduser().resolve()
                for r in configured.split(os.pathsep) if r.strip()]
    return [pathlib.Path.home().resolve(), pathlib.Path.cwd().resolve()]


def _within_a_root(target: pathlib.Path) -> bool:
    """True when target is inside one of the roots.

    The path is resolved first, so a symlink pointing outside is judged by where
    it lands rather than where it sits.
    """
    for root in roots():
        try:
            target.relative_to(root)
            return True
        except ValueError:
            continue
    return False


def ensure_within_roots(target: str | os.PathLike) -> pathlib.Path:
    """Resolve target and require it to sit inside a configured root.

    The browse boundary exists for the directory listing, but the same reasoning
    holds for every path this API touches: sampling reads file contents, import
    parses them, write creates them. A path that arrives from a request is
    confined the way a listing is, by the same roots and with symlinks resolved
    first. Raises BrowseError naming what is allowed instead.
    """
    p = pathlib.Path(target).expanduser().resolve()
    if not _within_a_root(p):
        allowed = ", ".join(str(r) for r in roots())
        raise BrowseError(
            f"{p} is outside the configured roots ({allowed}). Set "
            f"ARTIO_BROWSE_ROOTS to widen the boundary deliberately.")
    return p


def contract_summary(path: pathlib.Path) -> dict | None:
    """Contract metadata, or None if the file is not one.

    Read at browse time so the picker can show what a file is rather than only
    its name — choosing between six files called contract.yaml by filename alone
    is guessing.
    """
    try:
        if not path.is_file() or path.stat().st_size > 2_000_000:
            return None
        doc = yaml.safe_load(path.read_text()) or {}
    except (yaml.YAMLError, OSError, UnicodeDecodeError):
        return None
    if not isinstance(doc, dict) or "name" not in doc or "source" not in doc:
        return None
    return {
        "name": doc.get("name"),
        "flow": (doc.get("run") or {}).get("flow"),
        "source_kind": (doc.get("source") or {}).get("kind"),
        "table": (doc.get("destination") or {}).get("table"),
        "tokenized_columns": len((doc.get("tokenization") or {}).get("columns", [])),
    }


def contract_files(base: pathlib.Path) -> Iterator[pathlib.Path]:
    """YAML files under base, at most MAX_FOUND of them and after looking into
    at most MAX_WALKED directories. SKIP_DIRS and hidden directories are left
    out as the listing leaves them out, and a linked directory is not
    followed."""
    found = 0
    for walked, (here, dirs, files) in enumerate(os.walk(base)):
        if walked >= MAX_WALKED:
            return
        dirs[:] = sorted(d for d in dirs
                         if d not in SKIP_DIRS and (not d.startswith(".") or d == ".artio"))
        for name in sorted(files):
            if pathlib.Path(name).suffix.lower() in CONTRACT_SUFFIXES:
                yield pathlib.Path(here, name)
                found += 1
                if found >= MAX_FOUND:
                    return


def browse(path: str | None = None) -> dict:
    """List the directories and contract files at a path."""
    target = (pathlib.Path(path).expanduser() if path else roots()[0])
    try:
        target = target.resolve()
    except OSError as exc:
        raise BrowseError(f"cannot resolve {path}: {exc}") from exc

    if not _within_a_root(target):
        raise BrowseError(
            f"{target} is outside the browsable roots "
            f"({', '.join(str(r) for r in roots())}). Set ARTIO_BROWSE_ROOTS to widen it.")
    if not target.is_dir():
        raise BrowseError(f"{target} is not a directory")

    dirs: list[dict] = []
    files: list[dict] = []
    try:
        entries = sorted(target.iterdir(), key=lambda p: p.name.lower())[:MAX_ENTRIES]
    except PermissionError as exc:
        raise BrowseError(f"cannot read {target}: {exc}") from exc

    for entry in entries:
        if entry.name.startswith(".") and entry.name not in (".artio",):
            continue
        try:
            if entry.is_dir():
                if entry.name in SKIP_DIRS:
                    continue
                dirs.append({"name": entry.name, "path": str(entry)})
            elif entry.suffix.lower() in CONTRACT_SUFFIXES:
                files.append({
                    "name": entry.name,
                    "path": str(entry),
                    "size": entry.stat().st_size,
                    # A link that leads outside the roots is listed by name;
                    # what it leads to is not read.
                    "contract": (contract_summary(entry)
                                 if _within_a_root(entry.resolve()) else None),
                })
        except OSError:
            continue

    parent = str(target.parent) if _within_a_root(target.parent) and target.parent != target else None
    return {
        "path": str(target),
        "parent": parent,
        "roots": [str(r) for r in roots()],
        "dirs": dirs,
        "files": files,
        "truncated": len(entries) >= MAX_ENTRIES,
    }
