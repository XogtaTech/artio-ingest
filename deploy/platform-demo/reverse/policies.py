"""Render the vaults' reveal policies from grants.json.

    python3 reverse/policies.py <grants.json> <out dir> <issuer url> <jwks file name>

Writes custody-policy.json and keyring-policy.json into <out dir>. A grant's
"not_after" written as "+<n>d" becomes that many days from now, so a policy
re-applied by the estate never carries a lapsed grant; any other value is kept.
"""
import datetime
import json
import sys


def main(grants_path, out_dir, issuer, jwks):
    spec = json.load(open(grants_path))
    now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
    for vault in ("custody", "keyring"):
        part = spec[vault]
        grants = []
        for g in part["grants"]:
            g = dict(g)
            na = g.get("not_after", "")
            if na.startswith("+") and na.endswith("d"):
                g["not_after"] = (now + datetime.timedelta(days=int(na[1:-1]))).strftime("%Y-%m-%dT%H:%M:%SZ")
            if not g.get("approved_by"):
                g.pop("approved_by", None)
            grants.append(g)
        policy = {"issuers": [{"issuer": issuer, "jwks_file": jwks}], "grants": grants}
        if "bulk_above" in part:
            policy["bulk_above"] = part["bulk_above"]
        with open(f"{out_dir}/{vault}-policy.json", "w") as f:
            json.dump(policy, f, indent=2)
            f.write("\n")


if __name__ == "__main__":
    main(*sys.argv[1:5])
