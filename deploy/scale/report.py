"""The overnight scale run, written up.

Gathers what the run produced — results, contracts, run manifests, lineage,
catalog properties, fuzz logs — into one markdown document, then leaves the
metrics behind when the data is dropped.
"""

from __future__ import annotations

import collections
import datetime
import json
import pathlib
import re
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import emr_schema as S

ROOT = pathlib.Path.home() / ".snook" / "scale"
OUT = ROOT / "out"
STATE = ROOT / "state"
FUZZ = ROOT / "fuzz"
REPORT = OUT / "SCALE-REPORT.md"


def results(tag="full"):
    path = OUT / "results" / f"{tag}.jsonl"
    if not path.exists():
        return []
    return [json.loads(l) for l in path.read_text().splitlines() if l.strip()]


def lineage_stats():
    import lineage_check as L
    files = sorted(STATE.glob("*/runs/*/openlineage.json"))
    pipelines, cols, masked, evtypes = set(), 0, 0, collections.Counter()
    for path in files:
        pipelines.add(path.parts[-4])
        for ev in L.events(path):
            evtypes[ev.get("eventType", "?")] += 1
            for out in ev.get("outputs") or []:
                cl = ((out.get("facets") or {}).get("columnLineage") or {}).get("fields") or {}
                cols += len(cl)
                for spec in cl.values():
                    for inp in spec.get("inputFields") or []:
                        if any(t.get("masking") for t in inp.get("transformations") or []):
                            masked += 1
    return {"files": len(files), "pipelines": len(pipelines), "column_nodes": cols,
            "masked": masked, "events": dict(evtypes)}


def manifest_stats():
    runs = sorted(STATE.glob("*/runs/*/run.json"))
    outcomes = collections.Counter()
    rows = 0
    for path in runs:
        try:
            doc = json.loads(path.read_text())
        except json.JSONDecodeError:
            continue
        outcomes[doc.get("outcome", "?")] += 1
    ingests = sorted(STATE.glob("*/runs/*/ingest.manifest.json"))
    for path in ingests:
        try:
            doc = json.loads(path.read_text())
        except json.JSONDecodeError:
            continue
        rows += doc.get("rows", 0) or 0
    return {"run_manifests": len(runs), "outcomes": dict(outcomes),
            "ingest_manifests": len(ingests), "rows_ingested": rows}


def fuzz_stats():
    out = {}
    for log in sorted(FUZZ.glob("*.log")):
        text = log.read_text()
        execs = re.findall(r"execs: (\d+)", text)
        interesting = re.findall(r"new interesting: (\d+)", text)
        crashers = "FAIL" in text or "failure while testing seed" in text
        elapsed = re.findall(r"elapsed: (\S+)", text)
        out[log.stem] = {
            "execs": int(execs[-1]) if execs else 0,
            "corpus_added": int(interesting[-1]) if interesting else 0,
            "elapsed": elapsed[-1] if elapsed else "?",
            "crashers": crashers,
        }
    return out


def main():
    rows = results()
    ok = [r for r in rows if r.get("ok")]
    gaps = [r for r in rows if not r.get("ok") and r.get("execution_gap")]
    bad = [r for r in rows if not r.get("ok") and not r.get("execution_gap")]

    lin = lineage_stats()
    man = manifest_stats()
    fz = fuzz_stats()
    contracts = sorted(OUT.glob("contracts/*.yaml"))

    by_type = collections.defaultdict(lambda: [0, 0, 0])
    for r in rows:
        slot = 0 if r.get("ok") else (1 if r.get("execution_gap") else 2)
        by_type[r["source_type"]][slot] += 1

    now = datetime.datetime.now().strftime("%Y-%m-%d %H:%M")
    L = []
    L.append(f"# Scale run — {len(rows)} pipelines\n")
    L.append(f"_{now}. EMR schema, {len(S.TABLES)} tables, "
             f"{len(S.FILE_TYPES) + len(S.DB_TYPES)} source types, 2,000 rows each._\n")

    L.append("Every pipeline went through the platform the way a person would use it: "
             "register the connection, read the schema with the platform's own reader, "
             "classify with Presidio, accept the proposals, render and validate the "
             "contract, then run it. No contract here was hand-written — that would "
             "have tested the YAML parser and nothing else.\n")

    L.append("## Outcome\n")
    L.append(f"- **{len(ok)} ran end to end**")
    L.append(f"- **{len(gaps)} authored but unrunnable** — the platform has no execution path")
    L.append(f"- **{len(bad)} failed**\n")

    L.append("| source type | ran | no path | failed |")
    L.append("|---|---:|---:|---:|")
    for stype, (good, gap, fail) in sorted(by_type.items()):
        L.append(f"| {stype} | {good} | {gap} | {fail} |")
    L.append("")

    if gaps:
        L.append("## Authored but unrunnable\n")
        seen = {}
        for r in gaps:
            seen.setdefault(r["execution_gap"], set()).add(r["source_type"])
        for gap, types in seen.items():
            n = sum(1 for r in gaps if r["execution_gap"] == gap)
            L.append(f"**{', '.join(sorted(types))}** — {n} pipelines\n")
            L.append(f"> {gap}\n")

    if bad:
        L.append("## Failures\n")
        causes = collections.defaultdict(list)
        for r in bad:
            cause = r.get("error") or ""
            if not cause:
                err = (r["steps"].get("stderr") or "").strip().splitlines()
                cause = err[-1][:200] if err else f"exit {r['steps'].get('exit_code')}"
            key = cause
            for token in (r["pipeline"], r["table"], r["target"]):
                key = key.replace(token, "<name>")
            causes[key].append(r["pipeline"])
        for cause, pipes in sorted(causes.items(), key=lambda kv: -len(kv[1])):
            L.append(f"**{len(pipes)}×** `{cause}`\n")
            L.append(f"  e.g. {', '.join(pipes[:6])}\n")

    L.append("## What the run produced\n")
    L.append(f"- **{len(contracts)} contracts** rendered and validated by `snook-run validate`")
    L.append(f"- **{man['run_manifests']} run manifests** — outcomes {man['outcomes']}")
    L.append(f"- **{man['ingest_manifests']} ingest manifests**, {man['rows_ingested']:,} rows committed")
    L.append(f"- **{lin['files']} lineage documents** over {lin['pipelines']} pipelines: "
             f"{lin['column_nodes']} column nodes, {lin['masked']} masked, events {lin['events']}")
    L.append("")

    if ok:
        secs = sorted(r["seconds"] for r in ok)
        L.append("## Timing\n")
        L.append(f"median {secs[len(secs)//2]:.1f}s, p90 {secs[int(len(secs)*0.9)]:.1f}s, "
                 f"max {secs[-1]:.1f}s. Wall clock "
                 f"{sum(r['seconds'] for r in rows)/3600:.1f} h.\n")
        L.append("Presidio classification dominates a pipeline's cost; the ingest itself "
                 "is a small fraction of it.\n")

    try:
        import contextlib
        import io

        import recall as R
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            R.main()
        L.append("## Classifier recall against the schema\n")
        L.append("The schema records which columns are personal data because a person "
                 "wrote it down; the classifier never sees that. Recall is the number a "
                 "classification helper lives or dies by — a missed column is "
                 "unprotected data nobody knows about, while a false positive is only an "
                 "argument at review time.\n")
        L.append("```")
        L.append(buf.getvalue().rstrip())
        L.append("```\n")
    except Exception as exc:  # noqa: BLE001
        L.append(f"_recall measurement unavailable: {exc}_\n")

    if fz:
        L.append("## Fuzzing\n")
        L.append("| target | elapsed | executions | corpus added | crashers |")
        L.append("|---|---|---:|---:|---|")
        for name, s in sorted(fz.items()):
            L.append(f"| {name} | {s['elapsed']} | {s['execs']:,} | {s['corpus_added']} | "
                     f"{'**YES**' if s['crashers'] else 'none'} |")
        L.append("")

    REPORT.parent.mkdir(parents=True, exist_ok=True)
    REPORT.write_text("\n".join(L) + "\n")
    print(f"written: {REPORT}")
    print("\n".join(L[:40]))


if __name__ == "__main__":
    main()
