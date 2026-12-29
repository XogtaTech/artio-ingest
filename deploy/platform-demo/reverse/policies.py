"""Render the vaults' reveal policies from grants.json.

    python3 reverse/policies.py <grants.json> <out dir> <issuer url> <jwks file name>

Writes custody-policy.json and keyring-policy.json into <out dir>. A grant's
"not_after" written as "+<n>d" becomes that many days from now, so a policy
re-applied by the estate never carries a lapsed grant; any other value is kept.
"recipient_files" names public keys in <out dir>: the grant gets the fingerprint
of each one that is there, as its "recipients". Custody seals an export to no
other key, so without the acquirer's (GUIDE.md section 16) that grant exports nothing.
"""
import datetime
import hashlib
import json
import os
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
            keys = [os.path.join(out_dir, k) for k in g.pop("recipient_files", [])]
            found = ["sha256:" + hashlib.sha256(open(k, "rb").read()).hexdigest() for k in keys if os.path.exists(k)]
            if found:
                g["recipients"] = found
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
