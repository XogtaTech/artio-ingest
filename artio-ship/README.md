# artio-ship

**Part of Artio by [Xogta Technologies Limited](https://xogtatech.com)**

A single static binary that copies data to any major cloud storage platform,
with HashiCorp Vault credential management, pre-transfer SHA-256 checksumming,
and a manifest-as-trigger pattern for downstream consumers.

No JVM. No Python. No runtime dependencies. Just run the binary.

[![BUSL-1.1](https://img.shields.io/badge/License-BUSL--1.1-blue.svg)](../LICENSE)
[![xogtatech](https://img.shields.io/badge/by-xogtatech.com-navy)](https://xogtatech.com)

---

## Supported providers

| Provider | `--provider` | Default backend | Auth methods |
|---|---|---|---|
| Azure Data Lake Storage Gen2 | `azure` | azcopy (native on AIX) | `sas`, `service_principal` |
| Amazon S3 | `aws` | rclone (native on AIX) | `access_key`, `iam_role` |
| Google Cloud Storage | `gcs` | rclone (native on AIX) | `hmac`, `service_account` |
| MinIO / Wasabi / Backblaze B2 | `s3compat` | rclone (native on AIX) | `access_key` (the auth method is not checked; the Vault fields are `s3_*`) |

---

## Quick start

`artio-ship` is in the Artio binary release
([docs/INSTALL.md](../docs/INSTALL.md)). To build it instead, for this host or
another, see [Build from source](#build-from-source).

```bash
CGO_ENABLED=0 go build -o artio-ship ./cmd/artio-ship

# Azure ADLS Gen2 (default provider and default auth method sas).
# The default Vault auth method is approle, so role and secret ids are required
# unless --vault-auth-method token or kubernetes is chosen.
./artio-ship \
  --provider      azure \
  --bucket        myaccount/raw \
  --dest-path     /landing/2024 \
  --source        /data/exports \
  --auth-method   sas \
  --vault-addr    https://vault.internal:8200 \
  --vault-role-id "$VAULT_ROLE_ID" --vault-secret-id "$VAULT_SECRET_ID" \
  --vault-secret-path secret/data/artio-ship/azure

# Amazon S3
./artio-ship \
  --provider      aws \
  --bucket        my-s3-bucket \
  --region        us-east-1 \
  --source        /data/exports \
  --auth-method   access_key \
  --vault-role-id "$VAULT_ROLE_ID" --vault-secret-id "$VAULT_SECRET_ID" \
  --vault-secret-path secret/data/artio-ship/aws

# Google Cloud Storage
./artio-ship \
  --provider      gcs \
  --bucket        my-gcs-bucket \
  --source        /data/exports \
  --auth-method   service_account \
  --vault-role-id "$VAULT_ROLE_ID" --vault-secret-id "$VAULT_SECRET_ID" \
  --vault-secret-path secret/data/artio-ship/gcs

# MinIO (S3-compatible); --endpoint is required for s3compat
./artio-ship \
  --provider      s3compat \
  --bucket        my-minio-bucket \
  --endpoint      https://minio.internal:9000 \
  --source        /data/exports \
  --vault-role-id "$VAULT_ROLE_ID" --vault-secret-id "$VAULT_SECRET_ID" \
  --vault-secret-path secret/data/artio-ship/minio
```

---

## Backends

| Backend | Binaries needed | Notes |
|---|---|---|
| `native` | **none**, cloud SDKs compiled in | The only backend on AIX; default there. Azure (SAS/SP) through azblob, S3, s3compat and GCS via HMAC interop through aws-sdk-go-v2. No job-resume (a failed run starts over, and skips what is there already as `--overwrite` says); GCS `service_account` is refused (use rclone or hmac). Honours `--block-size-mb`, a numeric `--concurrency`, `--content-type`, `--recursive`, the include and exclude patterns and the time filters; and `--overwrite`, by the time it records in an object's `mtime` metadata as rclone does, or the store's own when there is none; other transfer flags are ignored |
| `azcopy` | azcopy on PATH | Azure only; job resume, tuned throughput. Every transfer flag is passed through |
| `rclone` | rclone on PATH | All providers. Honours overwrite, concurrency, bandwidth cap, `--recursive`, include/exclude, time filters and checksum mode. It is given the host's CA bundle (`SSL_CERT_FILE`, `SSL_CERT_DIR`) and proxy variables and no other part of its environment; block size, blob type, tier, content type and permissions are azcopy only |

Select with `--backend native|azcopy|rclone`. Default: `native` on AIX,
`azcopy` for Azure elsewhere, `rclone` otherwise. Azure SAS tokens used
with the native backend must be valid for the **Blob** endpoint (the SDK
talks to `blob.core.windows.net`; azcopy uses `dfs.core.windows.net`).

## Platform binaries

`scripts/release.sh` cross-compiles these targets into `dist/`, generates
`checksums.sha256`, and packages each as `.tar.gz` (`.zip` on Windows):

| Binary | Platform | Notes |
|---|---|---|
| `artio-ship-linux-amd64` | Linux x86-64 | ELF, statically linked. EDLR edge nodes, x86 servers |
| `artio-ship-linux-arm64` | Linux ARM64 | ELF, statically linked. AKS Graviton |
| `artio-ship-darwin-arm64` | macOS M1–M4 | Mach-O, native ARM64 |
| `artio-ship-darwin-amd64` | macOS Intel | Mach-O |
| `artio-ship-windows-amd64.exe` | Windows | PE |

AIX is not in the release script. Build it directly, native backend only:

```bash
GOOS=aix GOARCH=ppc64 CGO_ENABLED=0 go build -o dist/artio-ship-aix-ppc64 ./cmd/artio-ship
```

All binaries: `CGO_ENABLED=0`, zero shared library dependencies.

Verify on Linux:
```bash
ldd artio-ship-linux-amd64   # → "not a dynamic executable"
file artio-ship-linux-amd64  # → "statically linked"
```

---

## How it works

```
1.  Validate config, provider settings, and backend availability
2.  Convert ABFSS → HTTPS (Azure only, no-op for others; abfs:// is refused)
3.  Vault login     (AppRole / Token / Kubernetes), or CLOUDCOPY_AUTH_FILE,
                    or --bypass-vault
4.  Fetch the KV v2 secret; Provider.BuildCredentials() assembles typed credentials
5.  SHA-256 all source files   (streaming, pre-transfer; local sources only,
                                an HTTPS/ABFSS source is recorded as REMOTE)
6.  Provider.BuildDestURL()
7.  Backend.Copy()             (native, azcopy or rclone, with retry;
                                a failed transfer writes a FAILED manifest locally)
8.  Write manifest locally     (bytes + files + per-file SHA-256 + files_hash)
9.  Provider.BuildManifestURL()
10. Backend.CopyFile()  → _manifests/manifest_<jobId>.json  ← downstream trigger
                          (object metadata manifest_sha256=<hash>)
11. Delete local source        (optional, non-fatal)
12. Send webhook               (optional, non-fatal, 10 s timeout; same-origin
                                redirects only; a non-2xx answer is reported)
    Vault token revoked and credential byte slices zeroed on exit
```

Exit codes: `0` ok, `1` configuration, `2` Vault, `3` transfer, `4` manifest
upload. A manifest upload failure means the data landed but the trigger did
not; the log names the local manifest to upload by hand.

artio-ship does not read an artio-extract manifest: `run.json` records the
digest of the extract's manifest and of this one, which ties the two together.
An `--input-manifest` flag, to carry that link when artio-ship is run without
artio-run, is on the roadmap and not built.

---

## Vault secret structure

Field names below are the defaults; `--vault-secret-key-prefix` prepends a
prefix to every one of them.

### Azure SAS
```bash
vault kv put secret/artio-ship/azure \
  sas_token="?sv=2024-..."
```

### Azure Service Principal
```bash
vault kv put secret/artio-ship/azure \
  sp_tenant_id="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" \
  sp_client_id="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" \
  sp_client_secret="your-secret"
```

### AWS Access Key
```bash
vault kv put secret/artio-ship/aws \
  aws_access_key_id="AKIAIOSFODNN7EXAMPLE" \
  aws_secret_access_key="wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
  # aws_session_token optional (STS)
```

`iam_role` reads no fields: the backend uses the ambient credential chain
(instance profile, IRSA, environment).

### GCS HMAC
```bash
vault kv put secret/artio-ship/gcs \
  gcs_access_key_id="GOOG1EXAMPLE" \
  gcs_secret_access_key="gcs-secret"
```

### GCS Service Account JSON
```bash
vault kv put secret/artio-ship/gcs \
  gcs_service_account_json=@/path/to/sa.json
```

The JSON is handed to rclone in its environment, in no file and on no command
line; the native backend does not support it.

### S3-compatible (MinIO, Wasabi, Backblaze)
```bash
vault kv put secret/artio-ship/minio \
  s3_access_key_id="minioadmin" \
  s3_secret_access_key="minioadmin" \
  s3_endpoint="https://minio.internal:9000"  # optional — overridden by --endpoint
```

---

## Manifest trigger pattern

artio-ship is designed for pipeline workflows. The manifest JSON file uploaded
to `_manifests/` is the data contract between the copy job and downstream
consumers. The manifest appears in cloud storage only after all data files
have landed. It is written to `--log-dir` as `manifest_<jobId>.json` first.

```json
{
  "schema_version": "2.0",
  "job_id": "20240315_143022_12345",
  "timestamp": "2024-03-15T14:30:22Z",
  "status": "SUCCESS",
  "trigger_ready": true,
  "source": "/data/exports",
  "destination": "aws/my-s3-bucket/landing/2024",
  "bytes_transferred": 4194304,
  "files_transferred": 3,
  "elapsed_seconds": 12,
  "checksum": {
    "algorithm": "SHA-256",
    "source_type": "LOCAL",
    "files_hash": "a665a45920...",
    "file_count": 3,
    "total_bytes": 4194304,
    "files": [
      { "path": "part-00000.parquet", "size_bytes": 1048576,
        "sha256": "2cf24dba...", "last_modified": "2024-03-15T10:30:00Z" }
    ]
  },
  "manifest_sha256": "e3b0c44298fc..."
}
```

The full document also records the transfer options (`recursive`, `overwrite`,
`block_size_mb`, patterns, time filters, `tier`, `put_md5`, `md5_validation`,
`dry_run`), the backend's final status as `azcopy_status`, the auth method,
Vault address and secret path (never values), and `log_file`. Status is one of
`SUCCESS`, `FAILED`, `ABORTED`, `DRY_RUN`; `trigger_ready` is true only for
`SUCCESS`. `manifest_sha256` is computed over every field before it. A remote
source yields `source_type: REMOTE`, a null `files_hash`, an empty file list,
and a `validation_note` pointing at Content-MD5.

**Downstream validation** (three levels):
1. Check `trigger_ready == true`
2. Re-compute `files_hash` from the per-file entries (SHA-256 over the sorted
   per-file hashes), a quick full-set check with no re-download
3. After downloading: compute SHA-256 of each file, compare to `checksum.files[i].sha256`

The manifest lists the files the transfer selected, so with a pattern or a time
filter it holds those and no others. Each has an `outcome`: `sent`, or
`skipped` when `--overwrite` left the object already there. A skipped file's
`sha256` is still the source's, and the object may hold something else (an
edited file under `--overwrite false`), unless the entry also says
`"verified": true`: the object was read back and has the file's bytes. That is
done for skipped files when `--delete-on-success` is set. `files_transferred`
counts the sent ones. azcopy does not name the files it skipped, so when it
skipped any, no `outcome` is recorded.

Level 3 is what finds an object that changed after it was delivered: the store
does not report it, and running the transfer again skips it.
`--overwrite true` replaces it.
[tests/ship-s3](../tests/ship-s3/run.sh) runs both backends against a live S3
server, that case included; what it covers is in
[docs/measurements/2026-12-24-ship-s3](../docs/measurements/2026-12-24-ship-s3/README.md).

---

## All flags

### Provider
| Flag | Default | Description |
|---|---|---|
| `--provider` | `azure` | `azure` \| `aws` \| `gcs` \| `s3compat` |
| `--auth-method` | `sas` | Credential type in Vault |
| `--backend` | auto | `native` \| `azcopy` \| `rclone` (see [Backends](#backends)) |
| `--backend-bin` | auto | Path to binary if not on PATH |

### Destination
| Flag | Default | Description |
|---|---|---|
| `--bucket` | *required* | Azure: `account/container` \| Others: bucket name |
| `--dest-path` | `/` | Path within bucket |
| `--region` | | AWS/GCS region (e.g. `us-east-1`); native backend falls back to `us-east-1` |
| `--endpoint` | | S3-compat endpoint (e.g. `https://minio.internal:9000`); required for `s3compat` |
| `--source` | *required* | Local path, HTTPS URL, or ABFSS URL |

### Vault
| Flag | Default | Description |
|---|---|---|
| `--vault-addr` | `$VAULT_ADDR` | Vault server URL. https, certificate and name verified; plain http is refused, except to a loopback address with `ARTIO_ALLOW_LOOPBACK_HTTP=1` (development on one host) |
| `--vault-auth-method` | `approle` | `token` \| `approle` \| `kubernetes` |
| `--vault-token` | | Static token (never revoked) |
| `--vault-role-id` | | AppRole role ID |
| `--vault-secret-id` | | AppRole secret ID |
| `--vault-approle-mount` | `approle` | AppRole auth mount |
| `--vault-k8s-role` | | Kubernetes role name |
| `--vault-k8s-mount` | `kubernetes` | Kubernetes auth mount |
| `--vault-k8s-token-path` | `/var/run/secrets/kubernetes.io/serviceaccount/token` | Service account token file |
| `--vault-secret-path` | *required* | KV v2 data path |
| `--vault-secret-key-prefix` | | Field prefix in secret |
| `--vault-namespace` | | Enterprise/HCP namespace |
| `--vault-cacert` | `$VAULT_CACERT` | PEM CA that signed the Vault's certificate; the certificate and name are always verified (there is no skip option) |

### Transfer
| Flag | Default | Description |
|---|---|---|
| `--recursive` | `true` | Copy recursively |
| `--overwrite` | `ifSourceNewer` | `true`: send every file. `false`: leave an object that exists. `ifSourceNewer`: leave one that is not older than the file. `prompt`: azcopy only. A mode the backend cannot honour, or any other value, is refused at start-up. `false` and `ifSourceNewer` need permission to read the destination (S3: `s3:GetObject` and `s3:ListBucket`; Azure: Read) and fail at once without it. The default does not: with the flag left out and a credential that may only write, every file is sent, with one warning |
| `--include-pattern` | | Semicolon-separated globs on the file's name: `*.parquet;*.orc` |
| `--exclude-pattern` | | Semicolon-separated globs, `*.tmp;*.log`; an exclude wins over an include |
| `--include-after` | | ISO 8601: files modified at this time or later (this host's zone if it names none) |
| `--include-before` | | ISO 8601: files modified at this time or earlier |
| `--block-size-mb` | `8` | Upload block or part size 1–100 MiB (azcopy and native) |
| `--concurrency` | `AUTO` | Parallel transfers |
| `--cap-mbps` | `0` | Bandwidth cap (0=uncapped) |
| `--blob-type` | `Detect` | Blob type (azcopy only) |
| `--tier` | | `Hot` \| `Cool` \| `Archive` (azcopy only) |
| `--content-type` | | MIME type override (azcopy and native) |
| `--put-md5` | `true` | Compute and store MD5 |
| `--check-md5` | `FailIfDifferent` | MD5 validation mode (azcopy; rclone maps any value to `--checksum`) |
| `--preserve-permissions` | `false` | Preserve POSIX ACLs (azcopy, ADLS HNS only) |

### Retry
| Flag | Default | Description |
|---|---|---|
| `--max-retries` | `5` | Retry attempts. An answer that will not change is not retried: HTTP 401, 403, 404, 405 or 501 |
| `--retry-delay-sec` | `10` | Initial backoff (doubles each attempt) |

### Behaviour
| Flag | Default | Description |
|---|---|---|
| `--dry-run` | `false` | Write a local manifest with status `DRY_RUN` and stop: nothing is sent, deleted or posted |
| `--upload-manifest` | `true` | Upload manifest as trigger |
| `--delete-on-success` | `false` | Delete the files the transfer sent, and the directories that leaves empty. Each is hashed again first, and one that changed after its checksum was taken is kept. A file skipped because it was there already is deleted only once the object has been read back and is the same, which downloads it. The log names each file kept, and why |
| `--send-webhook` | `false` | POST manifest to webhook |
| `--webhook-url` | | Webhook endpoint (required with `--send-webhook`): `https`, or `http` (the receiver is the customer's: plain http to another host is warned, and the manifest records the webhook's origin and transport under `webhook`, never the path); user info in the URL is refused |
| `--log-level` | `INFO` | `DEBUG` \| `INFO` \| `WARNING` \| `ERROR` \| `NONE` |
| `--log-dir` | `/var/log/artio-ship` | Log and manifest directory |
| `--job-id` | auto | Custom job identifier (default `<UTC timestamp>_<pid>`) |
| `--bypass-vault` | `false` | Read creds from env (dev only) |
| `-v`, `--version` | | Print the version (set with `-ldflags "-X main.version=..."`) |

---

## Credentials from a contract (`CLOUDCOPY_AUTH_FILE`)

artio-run reads a contract's `transfer.auth_ref`. A `vault:` reference to a
whole secret (no `#key`) becomes `--vault-secret-path`. Any other reference
(`env:`, `file:`, `awssm:`, `azkv:`, `vault:...#key`) is resolved by
artio-run and handed over as `CLOUDCOPY_AUTH_FILE`, an owner-only file that
is removed when the step exits. artio-ship reads it in place of Vault:

- The value is the provider's credential set, with the same field names as
  the Vault secret above, as a JSON object:
  `{"s3_access_key_id": "...", "s3_secret_access_key": "...", "s3_endpoint": "https://..."}`.
  For `azure` a bare value is also accepted, and is the SAS token.
- `auth_method` in the object sets `--auth-method` when the flag is not
  given; without it the method comes from the fields that are present
  (`sas_token` gives `sas`, `sp_client_secret` gives `service_principal`,
  `aws_access_key_id` gives `access_key`, `gcs_service_account_json` gives
  `service_account`, `gcs_access_key_id` gives `hmac`). `region` sets `--region`
  the same way, and `s3_endpoint` sets `--endpoint`. A flag on the command
  line wins.
- It is read like every Artio secret: from `CLOUDCOPY_AUTH_FILE` (mode 0400
  or 0600), and from a plain `CLOUDCOPY_AUTH` only under
  `--allow-env-secrets` or `ARTIO_ALLOW_ENV_SECRETS=1`, with a warning.
  Without the opt-in, a plain `CLOUDCOPY_AUTH` is refused at startup.
- Given together with `--vault-secret-path` or `--bypass-vault` it is
  refused: one run has one credential source.
- The value is never logged. The log says only that the credentials came
  from `CLOUDCOPY_AUTH` and which auth method was used.

artio-run checks the shape before the run starts, so a reference that cannot
be a credential set (a lone secret key for `s3compat`, say) fails the run at
preflight, not after the extract. `CLOUDCOPY_AUTH_PREVIOUS_FILE`, which
artio-run also writes when the backend keeps a previous version, is not read:
a transfer has no fallback across a rotation.

## Dev without Vault

`--bypass-vault` skips Vault entirely; `--vault-secret-path` is then not
required. Credentials are read from these environment variables:

| Provider and auth | Variables |
|---|---|
| `azure` / `sas` | `SAS_TOKEN` |
| `azure` / `service_principal` | `SP_TENANT_ID`, `SP_CLIENT_ID`, `SP_CLIENT_SECRET` |
| `aws`, `s3compat` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optional `AWS_SESSION_TOKEN` |
| `gcs` / `hmac` | `GCS_ACCESS_KEY_ID`, `GCS_SECRET_ACCESS_KEY` |
| `gcs` / `service_account` | `GOOGLE_SA_JSON` (the JSON text) |

```bash
echo ".env.test" >> .gitignore   # ALWAYS first (already listed in this repo)

# Azure
cat > .env.test << EOT
export SAS_TOKEN="?sv=2024-..."
EOT

source .env.test
./artio-ship \
  --bypass-vault \
  --provider azure \
  --bucket myaccount/raw \
  --source /tmp/testdata

# AWS
export AWS_ACCESS_KEY_ID=AKID
export AWS_SECRET_ACCESS_KEY=SECRET
./artio-ship \
  --bypass-vault \
  --provider aws \
  --bucket my-bucket --region us-east-1 \
  --source /tmp/testdata
```

---

## Build from source

`go.mod` declares Go 1.26; `scripts/bootstrap.sh` still checks for 1.22, and
the Go toolchain resolves the difference by downloading the newer one when
`GOTOOLCHAIN` allows it. CI is the repository's `platform-ci` workflow
(`.github/workflows/ci.yml` at the repository root): gofmt, vet, govulncheck,
race-detected tests, and a static build of `cmd/artio-ship` for every
platform the Makefile names.

```bash
# First-time setup: download and verify modules, build, test
./scripts/bootstrap.sh

# Host binary
CGO_ENABLED=0 go build -o artio-ship ./cmd/artio-ship

# All release platforms, with checksums and archives, into dist/
./scripts/release.sh

# One platform (for an EDLR edge node)
./scripts/release.sh linux-amd64

# Tests and static checks
go test ./... -race -count=1
go vet ./... && golangci-lint run ./...   # .golangci.yml
```

The `Makefile` builds `./cmd/artio-ship`: `make all` for the five desktop and
server targets, `make dist-aix-ppc64` for AIX (the native backend is the only
one there). Integration tests in `internal/integration/` run only with
`ADLS_INTEGRATION=true` against a dev Vault and Azurite.

---

## Deploy to EDLR edge nodes

```bash
# Build Linux binary
./scripts/release.sh linux-amd64

# Deploy to one or more edge nodes: installs /usr/local/bin/artio-ship,
# provisions a per-node AppRole and writes its ids under /etc/adls-copy/
chmod +x scripts/deploy_edlr.sh
VAULT_ADDR=https://vault.internal:8200 \
VAULT_TOKEN=$TOKEN \
./scripts/deploy_edlr.sh edge01.edlr.internal edge02.edlr.internal
```

The systemd unit `scripts/systemd/adls-copy@.service` runs
`/usr/local/bin/artio-ship --provider azure` with the profile
`/etc/adls-copy/profiles/<profile>.env`
(`scripts/systemd/profiles/landing-daily.env.example`), whose
`STORAGE_ACCOUNT` and `CONTAINER` make its `--bucket`:

```bash
sudo systemctl start adls-copy@landing-daily
journalctl -u adls-copy@landing-daily -f
```

---

## Project structure

```
artio-ship/
├── cmd/
│   └── artio-ship/main.go             CLI entry point + pipeline
├── internal/
│   ├── provider/                      Cloud storage provider interface
│   │   ├── provider.go                Registry, Credentials, DestURL, CopyOptions
│   │   ├── azure/azure.go             ADLS Gen2 — SAS / Service Principal
│   │   ├── aws/aws.go                 S3 — access key / IAM role
│   │   ├── gcs/gcs.go                 GCS — HMAC / service account JSON
│   │   └── s3compat/s3compat.go       MinIO, Wasabi, Backblaze — endpoint override
│   ├── backend/                       Transfer backend abstraction
│   │   ├── backend.go                 Registry, CopyResult, DefaultBackend, TransferContextSetter
│   │   ├── azcopy/azcopy.go           Azure-optimised (azcopy binary)
│   │   ├── rclone/rclone.go           Universal (rclone binary)
│   │   └── native/native.go           SDK-native (azblob, aws-sdk-go-v2), AIX
│   ├── config/config.go               Multi-cloud config + validation
│   ├── vault/                         HashiCorp Vault HTTP client
│   │   ├── client.go                  Login, FetchRawSecret, RevokeToken
│   │   └── credentials.go             []byte zeroing credential store
│   ├── transfer/                      Checksummer, manifest, retry
│   │   ├── checksummer.go             Streaming SHA-256, files_hash
│   │   ├── manifest.go                JSON manifest + self-SHA-256 + trigger_ready
│   │   ├── uploader.go, runner.go     Pre-backend azcopy runner and uploader (used by the integration test)
│   │   ├── env.go                     Minimal subprocess environment
│   │   ├── abfss.go                   ABFSS → HTTPS converter
│   │   └── retry.go                   Exponential backoff
│   ├── integration/                   Opt-in end-to-end test (Vault + Azurite)
│   └── logging/secure.go              Credential-redacting logger
├── scripts/
│   ├── bootstrap.sh                   First-time setup
│   ├── release.sh                     Cross-compile + checksum + archive
│   ├── deploy_edlr.sh                 EDLR edge node deployment
│   ├── vault/adls-copy.hcl            Vault policy HCL
│   └── systemd/                       adls-copy@.service + profiles/*.env.example
├── .golangci.yml
├── CONTRIBUTING.md
├── go.mod                             cobra, azblob/azidentity and aws-sdk-go-v2 (native backend)
├── Makefile                           Platform builds of cmd/artio-ship, incl. dist-aix-ppc64
└── README.md
```

---

## Adding a new provider

1. Create `internal/provider/<name>/<name>.go`
2. Implement `provider.Provider` interface (7 methods: `Name`, `VaultFields`,
   `BuildCredentials`, `BuildDestURL`, `BuildManifestURL`, `Env`, `ValidateConfig`)
3. Register via `init()`:
   ```go
   func init() {
       provider.Register(provider.MyCloud, func() provider.Provider {
           return &MyCloudProvider{}
       })
   }
   ```
4. Add blank import to `cmd/artio-ship/main.go`
5. Add Vault secret schema to README
6. If the native backend should support it, add an uploader in `internal/backend/native/native.go`
7. Write tests — aim for 100% coverage of VaultFields, BuildCredentials, BuildDestURL, Env

---

## License

Business Source License 1.1, like the rest of this repository: see
[LICENSE](../LICENSE) at the repository root.

© 2026 Xogta Technologies Limited
