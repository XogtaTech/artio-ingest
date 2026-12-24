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
ok   native: the same transfer again: none sent, 7 skipped, and the manifest says so
ok   native: over what rclone sent: 7 skipped
ok   native: --overwrite false: the new file sent, the edited one left
ok   native: --overwrite ifSourceNewer: only the edited file sent
ok   native: --overwrite prompt: refused at start-up
ok   native: include and exclude patterns: 5 files sent, the same 5 in the manifest
ok   native: dry run: nothing sent, no trigger, the source kept
ok   native: a byte changed on the way: refused, exit 3, no trigger
ok   native: a wrong secret: exit 3, the server's reason in the log
ok   rclone: the same transfer again: none sent, 7 skipped, and the manifest says so
ok   rclone: over what native sent: 7 skipped
ok   rclone: --overwrite false: the new file sent, the edited one left
ok   rclone: --overwrite ifSourceNewer: only the edited file sent
ok   rclone: --overwrite prompt: refused at start-up
ok   rclone: include and exclude patterns: 5 files sent, the same 5 in the manifest
ok   rclone: dry run: nothing sent, no trigger, the source kept
ok   rclone: a byte changed on the way: refused, exit 3, no trigger
ok   rclone: a wrong secret: exit 3, the server's reason in the log
ok   the secret is in no log and no manifest
ok   native: a write-only credential: 7 sent, one warning, the source deleted
ok   native: write-only, --overwrite true: sent; false or ifSourceNewer: refused, not retried
ok   rclone: a write-only credential: 7 sent, one warning, the source deleted
ok   rclone: write-only, --overwrite true: sent; false or ifSourceNewer: refused, not retried
ok   native: an object changed on the server: the manifest's SHA-256 shows which
ok   native: delete, all 7 there already: 6 read back and deleted, the changed one kept
ok   native: --overwrite true: all 7 sent, the changed object replaced
ok   rclone: an object changed on the server: the manifest's SHA-256 shows which
ok   rclone: delete, all 7 there already: 6 read back and deleted, the changed one kept
ok   rclone: --overwrite true: all 7 sent, the changed object replaced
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

**What was there already.** Both backends skip a file whose object is not
older, and each reads the time the other recorded. Skipping compares no bytes:
to replace a damaged object, send with `--overwrite true`. Before
`--delete-on-success` deletes a file that was skipped, the object is read back
and compared with it.
