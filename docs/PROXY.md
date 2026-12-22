# Outbound proxies

Every HTTPS client in Artio — its own links (a Vault, Custody, Keyring,
Orchestra) and customer systems (Databricks Unity, a catalog, a git
provider, an OIDC provider) alike — honours `HTTPS_PROXY`, `HTTP_PROXY` and
`NO_PROXY`. TLS runs end to end inside the proxy's CONNECT tunnel and is
verified against the destination's name, never the proxy's. A proxy in use
is warned once per process with its credentials redacted, and recorded as
`proxy` in each run's evidence (`null` when there is none).

This page is the rule. [`proxy-conformance.json`](proxy-conformance.json)
is the rule as test vectors: every implementation in the estate loads that
file in its tests and passes every case, and a repository that carries a
copy of the file fails its CI when the copy differs from this repository's
`main`. A change to the rule is a change to the vectors first.

| Implementation | Where | Copy of the vectors |
|---|---|---|
| Go (`proxy.go`) | artio-secrets, artio-ship, artio-run, artio-extract, artio-tokstage, artio-load, artio-obs (one file, kept identical) | this file |
| Python (`egressproxy.py`) | artio-ingest-api | this file |
| Go (`netproxy`) | artio-custody `core/netproxy`, artio-keyring `internal/netproxy` | `testdata/proxy-conformance.json`, diff-checked |
| Go, Scala, Python | artio-etl, artio-dr, artio-orchestra | their own copies, diff-checked |

## Which variable

- An `https` or `wss` destination uses `HTTPS_PROXY`; an `http` or `ws`
  destination uses `HTTP_PROXY`. `HTTP_PROXY` never carries an https
  destination, and `HTTPS_PROXY` never carries an http one. Any other
  scheme is not proxied. `ALL_PROXY` is not read.
- Each variable is read upper case first. An empty (or white-space-only)
  value is unset, so an empty `HTTPS_PROXY` falls back to `https_proxy`.
- Both spellings set to **different** values is refused, naming the
  variable: curl, Python and Go disagree on which spelling wins, so Artio
  does not guess. Both set to the same value is fine.

## The proxy URL

- `scheme://[user:password@]host[:port][/]`. A bare `host:port` is
  `http://host:port`. A missing port is the scheme's default (http 80,
  https 443, socks5/socks5h 1080) — the JVM's own `https.proxyPort` default
  of 443 does not apply.
- Schemes, per runtime. A scheme the runtime cannot reach a proxy over is
  **refused at startup**, naming the variable, even when no destination
  would use that variable — never silently ignored:

  | Runtime | Accepted | Why the others are refused |
  |---|---|---|
  | Go | `http`, `https`, `socks5`, `socks5h` | — |
  | Python (urllib, httpx) | `http` | urllib speaks to a proxy in clear and has no SOCKS; an `https://` proxy would get its CONNECT unencrypted |
  | JVM (`https.proxyHost`) | `http` | the JVM's HTTP proxy is reached in clear (no TLS to the proxy); SOCKS is a different mechanism |

- Refused, naming the variable and never echoing the value (it may carry a
  password): white space, a port that is not 1–65535 or is empty, no host,
  a path other than `/`, a query or a fragment, an unparseable URL.

## `NO_PROXY`

Comma-separated; white space around entries and empty entries are ignored;
matching ignores case and a trailing dot.

| Entry | Matches |
|---|---|
| `*` | every destination |
| `example.com` | `example.com` and every name under it |
| `.example.com`, `*.example.com` | names under `example.com`, **not** `example.com` itself (as Go reads it) |
| `192.0.2.7`, `2001:db8::1`, `[2001:db8::1]` | that address, any port |
| `10.0.0.0/8`, `2001:db8::/32` | addresses in the range (an IPv4-mapped IPv6 destination counts as its IPv4 address) |
| `api.example.com:8443` | that name and names under it, on port 8443 only |
| `192.0.2.7:8443`, `[2001:db8::1]:8443` | that address on port 8443 only |

The port is compared with the destination's port, or the scheme's default
when the URL has none. A name entry never matches an IP-literal destination.

Anything else is **refused at startup**, naming the variable and the entry's
position: a URL (`http://host`), a path, credentials, a wildcard other than a
leading `*.`, an empty label (`a..b`), a lone `.` or `*.`, an empty or
non-numeric port or one outside 1–65535, a CIDR with a port or a bad prefix,
brackets around something that is not an IPv6 address, an unclosed `[`, white
space inside an entry, and a name whose last label is all digits (`10.0.0`,
a partial address: use a CIDR). A malformed `NO_PROXY` is refused even when
no proxy is set.

## Always direct

Whatever the variables say, these destinations are reached directly. They
are host-local by definition: a proxy cannot reach them, and a token must not
be handed to one on their behalf.

- loopback: `localhost`, names under `.localhost`, `127.0.0.0/8`, `::1`
  (and their IPv4-mapped forms);
- link-local, where cloud instance metadata lives: `169.254.0.0/16`,
  `fe80::/10` (with or without a zone);
- metadata names: `metadata.google.internal`, `fd00:ec2::254`,
  `fd00:ec2::23`;
- the in-cluster Kubernetes API: the value of `KUBERNETES_SERVICE_HOST` (a
  name, or an address compared as an address), `kubernetes.default`,
  `kubernetes.default.svc` and the names under it.

An address is recognised however it is written, because the resolver the
HTTP stack ends up in may read it as one even where the URL parser does not:
a host of one to four all-numeric parts is read as `inet_aton` reads it
(each part decimal, `0x` hex or `0`-led octal, the last part filling the
remaining bytes), so `2852039166`, `0xa9fea9fe`, `0251.0376.0251.0376`,
`169.254.43518` and `169.16689662` are all `169.254.169.254`; an address in
the NAT64 well-known prefix `64:ff9b::/96` is read as the IPv4 address it
embeds; an IPv6 address in any spelling (leading zeros, upper case, written
out in full) is compared as an address. A numeric form that does not make an
IPv4 address (`08.1.1.1`, `4294967296`) is a name. These readings decide
only what is always direct; `NO_PROXY` address and CIDR entries match
address literals as written.

## Explicit JVM properties

A JVM given `-Dhttps.proxyHost` or `-Dhttp.proxyHost` (on its command line
or in `JAVA_TOOL_OPTIONS`) was configured on purpose, and that wins over
`HTTPS_PROXY`, `HTTP_PROXY` and `NO_PROXY`: the JVM's own proxy properties
and `http.nonProxyHosts` decide. Each `-D` value that disagrees with a
variable is warned once, naming both, and the always-direct destinations
above stay direct. Every JVM component follows this: artio-dr's daemon and
Spark driver (`ProxyEnvironment`), Orchestra's Java and Spark runners, and
artio-etl's reveal jar. Without an explicit `-D`, the variables decide.

## Known limit: JVMs that rely on `http.nonProxyHosts`

Where a job's JVM is handed the rule as `-Dhttp.nonProxyHosts` (Orchestra's
runners, and any JVM under an explicit `-D` proxy), always-direct is a list
of host patterns, and a pattern cannot name inet_aton's hex and octal
spellings of an address without also matching ordinary names. The JDK
itself refuses those spellings as addresses (unless the JVM runs with
`-Djdk.net.allowAmbiguousIPAddressLiterals=true`), so it treats them as
names and sends them to the proxy, where the rule goes direct. The decimal
forms the JDK does read as addresses (`2852039166`, `169.16689662`,
`2130706433`) and the NAT64 forms are listed exactly. Eight vectors are
decided this way by such a JVM, each named in Orchestra's
`tests/runtime/test_proxy_conformance_jvm.py`:

- `http://0xa9fea9fe/…` and `http://0XA9FEA9FE/…` (169.254.169.254 as one
  hex number);
- `http://0xa9.0xfe.0xa9.0xfe/…` (hex parts);
- `http://0251.0376.0251.0376/…` (octal parts);
- `http://0251.254.0xa9.254/…` (mixed bases);
- `https://0x7f.1:8200/` (127.0.0.1 in hex and decimal parts);
- `http://[FD00:0EC2::0254]/…` and `http://[fd00:ec2:0::23]/` (the AWS
  metadata addresses in IPv6 spellings the patterns do not list).

The reveal jar, artio-dr's `RuleSelector` and every Go and Python client
apply the rule itself and decide all eight direct; nothing in Artio writes
these spellings.

## The vectors

Each case in `proxy-conformance.json` sets exactly the variables in `env` —
every other variable the rule reads is unset — and asks what a request to
`url` does:

- `"direct"`;
- `"proxy <scheme>://<host>:<port>"`, credentials left out and the default
  port written;
- `"refused <VARIABLE>"`: loading the environment fails, and the message
  names that variable.

`expect_by_runtime` overrides `expect` for one runtime (`go`, `python`,
`jvm`); `runtimes.<name>.proxy_schemes` is the scheme list that runtime must
accept. `record`, when present, is the redacted proxy the run records
(`null` for none; both proxies as `https:<a> http:<b>` when they differ).
`must_not_contain` is text a refusal must not echo.
