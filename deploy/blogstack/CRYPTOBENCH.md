# Both directions, at ten million

`cryptobench` measures what the pipeline benchmark cannot: the vault's own
throughput, in both directions, with the data going to the key.

Ten million values, two requests in flight, one vault with a synchronous
standby. Every chunk is verified on a sample before it is counted — a benchmark
that measured a vault returning the wrong plaintext quickly would be worse than
no number.

| | wall | rate |
|---|---|---|
| **encrypt, cold** (every subject mints a key) | 164.3s | 60,857/s |
| **encrypt, warm** (every subject resolves) | 46.6s | 214,663/s |
| **decrypt** | 10.0s | **1,003,357/s** |

## Why the three differ so much

**Minting is the expensive direction, and it is bounded by durability rather
than by cryptography.** Every new subject is a row that has to reach a
synchronous standby before the key can be handed out. 60,857/s is the rate at
which this vault can promise that a key exists somewhere it will survive.

**Resolving is three and a half times faster** because the row already exists:
the work is a batched read and an unwrap, with no commit and no standby to wait
for.

**Decrypting is faster again by another factor of five**, and it is the number
that surprised us. It does no writing at all — no mint, no sighting, no commit
— so what remains is a batched lookup and two AES-GCM operations per value: one
to unwrap the subject's key, one to open the value. At a million values a
second the vault is not the bottleneck in any read path a person is waiting on.

That asymmetry is worth stating plainly because it inverts the usual worry.
Sending data to the vault rather than keys to the pipeline costs 3–16% on the
nightly load (see RESULTS.md), and buys a read path that runs at a million
values a second while the key never leaves.

## What the index costs

The resolve index is a map, and its cost is the reason
`artio-keyring/core/shardidx` exists:

    10,000,001 subjects loaded in 5.6s, 1,335 MB resident

On macOS much of that is compressed or paged out while a run is in flight, so
the process appears to hold 13 MB. Under `mlockall` on Linux nothing can be
paged or compressed, which is why the containerised vault was OOM-killed at
both 4 GB and 10 GB: the whole 1.3 GB stays resident, and Go's heap churn
during minting stays with it.

The mapped index removes this rather than budgeting for it — the entries leave
the heap entirely, and it holds identifiers rather than keys, so the file is
not a secret.
