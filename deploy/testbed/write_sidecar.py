"""Write the input manifest an ingest-only run expects beside its data.

A file that is already Parquet is committed by reference rather than converted,
so the loader is handed a manifest describing it — schema, checksum, row count —
instead of producing one itself. Nothing in the shipped tooling writes that
manifest: the scale harness grew its own copy inline, which is why the testbed's
parquet source has never been runnable.

The schema comes from the contract's own field list rather than being re-read
from the file. The run compares the two, and deriving them separately is exactly
how they come to disagree.

    python write_sidecar.py <contract.yaml>
"""
import hashlib
import json
import pathlib
import sys

import yaml


def fingerprint(fields: list[dict]) -> str:
    """The platform's schema fingerprint, byte for byte.

    sha256 over json.Marshal of sorted [NAME_UPPER, type, "true"/"false"]
    triples — the construction snook-extract and snook-run both use. It has to
    match exactly, or the run reports drift on its first execution.
    """
    canon = sorted(
        [[f["name"].upper(), f.get("type", "string"),
          "true" if f.get("nullable", True) else "false"] for f in fields],
        key=lambda t: (t[0], t[1]))
    return "sha256:" + hashlib.sha256(
        json.dumps(canon, separators=(",", ":")).encode()).hexdigest()


def main(contract_path: str) -> int:
    doc = yaml.safe_load(pathlib.Path(contract_path).read_text())
    source = doc.get("source") or {}
    data = pathlib.Path(source.get("path") or source.get("data") or "")
    if not data.is_file():
        print(f"source file not found: {data}", file=sys.stderr)
        return 1

    fields = (doc.get("schema") or {}).get("fields") or []
    if not fields:
        print("contract has no schema to describe the file with", file=sys.stderr)
        return 1
    # A skipped column is not in the file, so it is not in the manifest either.
    written = [f for f in fields if not f.get("skip")]

    digest = hashlib.sha256(data.read_bytes()).hexdigest()
    rows = 0
    try:
        import pyarrow.parquet as pq
        rows = pq.ParquetFile(data).metadata.num_rows
    except Exception:  # noqa: BLE001 — the row count is informational
        pass

    manifest = {
        "manifest_version": "1",
        "tool": "write-sidecar",
        "tool_version": "1",
        "mode": "files",
        "table": doc.get("name", data.stem),
        "source": {"data_path": str(data), "data_sha256": "sha256:" + digest},
        "output": {"path": str(data), "bytes": data.stat().st_size,
                   "sha256": "sha256:" + digest, "rows": rows},
        "schema": {"fields": written, "fingerprint": fingerprint(written)},
        # Fixed rather than now(): the manifest describes a file that already
        # exists, and stamping it with the moment it was described would make
        # two identical preparations differ.
        "started_at": "1970-01-01T00:00:00Z",
        "completed_at": "1970-01-01T00:00:00Z",
        "chain": {"self_sha256": "sha256:" + digest},
    }
    out = data.with_suffix(data.suffix + ".manifest.json")
    out.write_text(json.dumps(manifest, indent=2))
    print(f"wrote {out} — {len(written)} columns, {rows} rows")
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        raise SystemExit(2)
    raise SystemExit(main(sys.argv[1]))
