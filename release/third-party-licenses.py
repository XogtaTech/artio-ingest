#!/usr/bin/env python3
"""Write THIRD_PARTY_LICENSES.txt: the licence and NOTICE text of every
third-party Go module linked into the binaries release/package.sh ships.

THIRD_PARTY_NOTICES.md says what the platform uses and why; this file carries
the texts the dependencies' licences require to travel with a binary (the MIT
and BSD copyright and permission notices, every Apache-2.0 NOTICE file, and
the MPL-2.0 pointer to source). It is generated, not written, so it is only
as current as its last run: re-run it whenever a go.mod or go.sum changes.

    python3 release/third-party-licenses.py            # rewrite the file
    python3 release/third-party-licenses.py --check    # exit 1 if stale

The licence identifier beside each module is go-licenses' classification
(github.com/google/go-licenses/v2), which this runs with `go run`.
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT = ROOT / "THIRD_PARTY_LICENSES.txt"
GO_LICENSES = "github.com/google/go-licenses/v2@v2.0.1"

# The binaries release/package.sh builds from this repository, and the
# platforms it builds them for. artio-etl is built from its own repository and
# carries its own notices.
TOOLS = ["artio-decode", "artio-extract", "artio-ship", "artio-load", "artio-run"]
TARGETS = [("linux", "amd64", TOOLS), ("linux", "arm64", TOOLS),
           ("linux", "ppc64le", TOOLS), ("darwin", "amd64", TOOLS),
           ("darwin", "arm64", TOOLS), ("aix", "ppc64", ["artio-decode", "artio-ship"])]

# The licensor's own modules are not third-party; its copies of others' code
# are, whatever their module paths say: Apache Iceberg Go (this repository's
# third_party/iceberg-go), colinmarc/hdfs (artio-dr's third_party/hdfs,
# which that copy's HDFS FileIO links) and hamba/avro (the fork
# github.com/xogtatech/avro/v2).
FIRST_PARTY = "github.com/xogtatech/"
VENDORED = ("github.com/xogtatech/artio-ingest/third_party/",
            "github.com/xogtatech/artio-dr/third_party/",
            "github.com/xogtatech/avro/")
LICENCE_PREFIXES = ("LICENSE", "LICENCE", "COPYING", "UNLICENSE")
NOTICE_PREFIXES = ("NOTICE",)
NOT_TEXT = (".go", ".s", ".c", ".h", ".sh", ".py", ".json", ".yml", ".yaml")


def run(cmd: list[str], cwd: pathlib.Path, env: dict[str, str]) -> str:
    return subprocess.run(cmd, cwd=cwd, env=env, check=True, text=True,
                          capture_output=True).stdout


def go_env(goos: str, goarch: str) -> dict[str, str]:
    env = dict(os.environ, GOOS=goos, GOARCH=goarch, CGO_ENABLED="0")
    # go-licenses reads the standard library from GOROOT; a toolchain that
    # go.mod selected lives elsewhere than the go on PATH, so name it.
    env["GOROOT"] = run(["go", "env", "GOROOT"], ROOT / "artio-run", env).strip()
    return env


def third_party(path: str) -> bool:
    return not path.startswith(FIRST_PARTY) or path.startswith(VENDORED)


def modules() -> dict[str, dict]:
    """Every third-party module linked into any shipped binary on any target,
    with the directories of the packages of it that are linked."""
    found: dict[str, dict] = {}
    fmt = "{{if not .Standard}}{{with .Module}}{{.Path}}\t{{.Version}}\t{{.Dir}}" \
          "{{with .Replace}}\t{{.Version}}\t{{.Dir}}{{end}}{{end}}\t{{.Dir}}{{end}}"
    for goos, goarch, tools in TARGETS:
        env = go_env(goos, goarch)
        for tool in tools:
            out = run(["go", "list", "-deps", "-f", fmt, f"./cmd/{tool}"], ROOT / tool, env)
            for line in out.splitlines():
                parts = line.split("\t")
                if len(parts) < 4 or not third_party(parts[0]):
                    continue
                path, version, d, pkg = parts[0], parts[1], parts[2], parts[-1]
                if len(parts) == 6:
                    version, d = parts[3] or version, parts[4]
                m = found.setdefault(path, {"version": version, "dir": d,
                                            "tools": set(), "pkgdirs": set()})
                m["tools"].add(tool)
                m["pkgdirs"].add(pkg)
    return found


def classify() -> dict[str, str]:
    """Licence identifier per library path, from go-licenses."""
    ids: dict[str, str] = {}
    for goos, goarch, tools in TARGETS:
        env = go_env(goos, goarch)
        for tool in tools:
            proc = subprocess.run(
                ["go", "run", GO_LICENSES, "report", f"./cmd/{tool}",
                 "--ignore", "github.com/xogtatech/artio-ingest/artio-",
                 "--ignore", "github.com/xogtatech/artio-keyring",
                 "--ignore", "github.com/xogtatech/gomainframe",
                 "--ignore", "github.com/xogtatech/mainframeconv"],
                cwd=ROOT / tool, env=env, text=True, capture_output=True)
            for line in proc.stdout.splitlines():
                lib, _, kind = line.rpartition(",")
                lib = lib.split(",")[0]
                if lib:
                    ids[lib] = kind
    return ids


def texts(root: pathlib.Path, pkgdirs: set[str]) -> tuple[list[pathlib.Path], list[pathlib.Path]]:
    """The licence and NOTICE files of a module: at its root, and in any linked
    package's directory or the directories between it and the root (a package
    copied from elsewhere often carries its own, e.g. golang-lru's simplelru)."""
    dirs = {root}
    for pkg in pkgdirs:
        d = pathlib.Path(pkg)
        while d != root and root in d.parents:
            dirs.add(d)
            d = d.parent
    lic: list[pathlib.Path] = []
    notice: list[pathlib.Path] = []
    for d in sorted(dirs):
        if not d.is_dir():
            continue
        for p in sorted(d.iterdir()):
            if not p.is_file() or p.name.lower().endswith(NOT_TEXT):
                continue
            if p.name.upper().startswith(LICENCE_PREFIXES):
                lic.append(p)
            elif p.name.upper().startswith(NOTICE_PREFIXES):
                notice.append(p)
    return lic, notice


def owner(lib: str, mods: dict[str, dict]) -> str:
    """The module a go-licenses library path belongs to: the longest prefix."""
    best = ""
    for path in mods:
        if (lib == path or lib.startswith(path + "/")) and len(path) > len(best):
            best = path
    return best


def render() -> str:
    mods = modules()
    ids = classify()
    out = [
        "Third-party licences",
        "====================",
        "",
        "The licence and NOTICE texts of the third-party Go modules linked into the",
        "binaries built from this repository (" + ", ".join(TOOLS) + ").",
        "Generated by release/third-party-licenses.py; do not edit by hand.",
        "THIRD_PARTY_NOTICES.md is the readable account of what is used and why.",
        "",
        "Each module's source is available at its module path and version, through",
        "the Go module proxy (https://proxy.golang.org) or the repository the path",
        "names.",
        "",
    ]
    missing = []
    for path in sorted(mods):
        m = mods[path]
        d = pathlib.Path(m["dir"])
        lic, notice = texts(d, m["pkgdirs"])
        kinds = sorted({k for lib, k in ids.items() if owner(lib, mods) == path})
        out += ["", "-" * 78,
                f"{path} {m['version']}",
                f"Licence: {', '.join(kinds) or 'see text'}",
                f"Used by: {', '.join(t for t in TOOLS if t in m['tools'])}",
                f"Source: https://pkg.go.dev/{path}@{m['version']}",
                "-" * 78]
        if not lic:
            missing.append(path)
        for p in lic + notice:
            out += ["", f"--- {p.relative_to(d).as_posix()} ---", "",
                    p.read_text(encoding="utf-8", errors="replace").rstrip()]
    if missing:
        sys.exit("no licence file found for: " + ", ".join(missing))
    return "\n".join(out) + "\n"


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true", help="exit 1 if the file is stale")
    a = ap.parse_args()
    text = render()
    if a.check:
        if not OUT.exists() or OUT.read_text(encoding="utf-8") != text:
            sys.exit(f"{OUT.name} is stale: run release/third-party-licenses.py")
        return
    OUT.write_text(text, encoding="utf-8")
    print(f"wrote {OUT.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
