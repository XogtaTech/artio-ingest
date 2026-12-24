# artio-ship over the S3 protocol, 24 December 2026

`tests/ship-s3/run.sh` runs `artio-ship` against Versity S3 Gateway v1.11.0
over TLS, in containers on one machine, and reads everything back with rclone
under its own configuration. CI runs the same script. Its output here
(Docker on an Apple silicon Mac):

```
ok   native: provider s3compat (access_key): 7 files, every SHA-256 read back, trigger last
ok   native: provider aws (access_key): 7 files, every SHA-256 read back, trigger last
ok   native: provider aws (iam_role): 7 files, every SHA-256 read back, trigger last
ok   native: provider gcs (hmac): 7 files, every SHA-256 read back, trigger last
ok   rclone: provider s3compat (access_key): 7 files, every SHA-256 read back, trigger last
ok   rclone: provider aws (access_key): 7 files, every SHA-256 read back, trigger last
ok   rclone: provider aws (iam_role): 7 files, every SHA-256 read back, trigger last
ok   rclone: provider gcs (hmac): 7 files, every SHA-256 read back, trigger last
ok   native: the same transfer again: 7 of 7 files sent
ok   native: include and exclude patterns: 5 files sent, the same 5 in the manifest
ok   native: dry run: nothing sent, no trigger, the source kept
ok   native: a byte changed on the way: refused, exit 3, no trigger
ok   native: a wrong secret: exit 3, the server's reason in the log
ok   rclone: the same transfer again: 0 of 7 files sent
ok   rclone: include and exclude patterns: 5 files sent, the same 5 in the manifest
ok   rclone: dry run: nothing sent, no trigger, the source kept
ok   rclone: a byte changed on the way: refused, exit 3, no trigger
ok   rclone: a wrong secret: exit 3, the server's reason in the log
ok   the secret is in no log and no manifest
ok   native: an object changed on the server: the manifest's SHA-256 shows which
ok   rclone: an object changed on the server: the manifest's SHA-256 shows which
ok   native: server down when it started: whole, on attempt 2
ok   rclone: server down when it started: whole, on attempt 1
== artio-ship over S3: passed
```

**Covered.** The `native` and `rclone` (v1.71.2) backends, each with the
`s3compat`, `aws` (access key, and the ambient chain `iam_role` uses, read here
from the environment) and `gcs` (HMAC) providers. The `aws` and `gcs` providers
used the host names AWS and GCS have, which resolved to the gateway. Seven
files: one of three parts, one of exactly one part, a small one, an empty one,
nested ones, and a name with spaces, an accent and a plus sign.

**Not covered.** AWS, Google Cloud Storage and Azure themselves; the `azcopy`
backend and Azure in either backend; a GCS service account; an instance
profile or web identity; Vault, which has its own tests; rates.

**A repeat.** The rclone backend skips what the server already holds
(`--overwrite ifSourceNewer`, the default); the native backend sends every file
again. Neither compares an existing object's bytes with the manifest, so to
replace a damaged object, delete it first or send with `--backend native`.
