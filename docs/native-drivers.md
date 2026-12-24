# Native drivers are a runtime prerequisite, not a bundled component

Two of artio-extract's source types need a C library that this project does not
ship: DB2 (`-tags db2sql`, IBM's CLI driver) and generic ODBC (`-tags odbcsql`,
a driver manager such as unixODBC). Everything else — Postgres, MySQL, SQL
Server, Oracle, Sybase, Kafka, files — is pure Go and needs nothing installed.

**These are the operator's dependency to install, on the machine that runs the
extract.** They are deliberately not vendored, not bundled in the release
artifacts, and not downloaded by the build. Three reasons, in order of how hard
they are to argue with:

1. **Licence.** IBM's CLI driver is redistributed under IBM's terms, not
   Apache-2.0. Putting it in our artifacts makes us a redistributor of someone
   else's licensed binary, and makes the tarball's licence a question rather
   than a fact. See THIRD_PARTY_NOTICES.md for what we do ship.
2. **It is a host dependency, not a build dependency.** The library has to
   match the machine and architecture doing the work — the same reason there is
   no single artifact that runs on both AIX ppc64 and macOS arm64. An operator
   who already runs DB2 has a supported driver for their platform; a copy we
   guessed at would be worse.
3. **The default binary must stay pure Go.** These tags turn cgo on, which
   costs static cross-compilation. The untagged build is what CI builds and
   what ships, and that is the "all-Go, no-JVM" property the platform is for.
   Both tagged variants are extra artifacts for hosts that need them.

## ODBC (`-tags odbcsql`)

macOS has not shipped ODBC headers since it dropped iODBC, so `sql.h` is absent
from the SDK and the build fails at cgo with `'sql.h' file not found`. Install
a driver manager:

    brew install unixodbc                        # macOS
    apt-get install unixodbc-dev                 # Debian/Ubuntu
    dnf install unixODBC-devel                   # RHEL/Fedora

Then build against it:

    U=$(brew --prefix unixodbc)
    CGO_ENABLED=1 \
      CGO_CFLAGS="-I$U/include" \
      CGO_LDFLAGS="-L$U/lib -lodbc" \
      go build -tags odbcsql ./cmd/artio-extract

Two harmless linker warnings on Apple Silicon: `ignoring duplicate libraries:
'-lodbc'`, and a search for `/usr/local/opt/unixodbc/lib`, which is the Intel
Homebrew prefix hard-coded in the `alexbrainman/odbc` cgo directives. The
explicit `-L` above is what actually resolves the library.

Unlike DB2, no post-link step is needed: Homebrew's `libodbc.2.dylib` records an
absolute install name, so the binary resolves it with no environment set.

### What is tested, and what an ODBC driver decides

Tested with unixODBC and psqlodbc 13.02 against PostgreSQL 17, in CI and in
[docs/measurements/2026-12-24-odbc](measurements/2026-12-24-odbc/README.md).
Another database's driver is yours to prove first: extract a table whose values
you know, and compare.

- DECIMAL and NUMERIC land as the exact text the driver gives, and dates and
  times as text with no zone (`2026-03-08 02:30:00.5`), because ODBC describes
  none.
- **A column that does hold instants** (Postgres `timestamptz`) arrives in the
  database session's zone with nothing to say so. Make that zone UTC, in the
  connection string (psqlodbc: `ConnSettings=SET TimeZone=UTC`) or for the
  account, or cast the column in the query. In a zone with daylight saving, the
  repeated hour in autumn makes such a column unsafe as a watermark.
- A type ODBC has no name for lands as text. A TINYINT lands as SMALLINT, as
  ODBC does not say whether it is signed. psqlodbc gives a boolean as `0`/`1`
  text unless the connection string has `BoolsAsChar=0`.
- psqlodbc reads a whole result into memory unless told otherwise: for a large
  table add `UseDeclareFetch=1;Fetch=10000`.
- `-sample`, and a parallel read of a non-numeric column, use `LIMIT`; on a
  database without it they fail and say so. The extract itself, incremental
  windows and a parallel read of a numeric column are plain SQL.

A driver manager is not a driver. `unixodbc` provides the ODBC API; the
database's own ODBC driver still has to be installed and registered in
`odbcinst.ini` for a DSN to connect.

## DB2 (`-tags db2sql`)

See [db2-setup.md](db2-setup.md), which covers the arm64 macOS clidriver
download, the CGO flags, and — the part that wastes an afternoon — the
`install_name_tool` step. IBM's `libdb2.dylib` records a *bare* install name, so
dyld ignores rpath and `DYLD_*` is stripped when a subprocess is spawned; the
binary works from a shell and fails the moment artio-ingest-api runs it, until the
dependency is repointed at an absolute path.

On some AMD processors (seen on an AMD Ryzen 7 7735HS under Linux, 2026-12-15;
an AMD Ryzen 5 PRO 8500GE was not affected) IBM's crypto library inside the
clidriver (ICC) spins one core at 100% while it seeds itself, and the connect
never reaches the network. IBM's own `db2cli validate -connect` does the same,
so it is the driver, not artio-extract. Two things help:

- The library is started by the encrypted logon the driver negotiates by
  default. `AUTHENTICATION=SERVER` in the connection string sends the password
  as it is and never starts it: 39 of 39 parallel connects succeeded that way,
  0 of 39 without it. Only over TLS (`SECURITY=SSL`) or to a database on the
  same host's loopback, as the platform demo's Db2 is.
- `ICC_TRNG=TRNG_ALT`, IBM's alternative entropy source, makes the spin rare
  for a single connect but not under many at once. A Linux artio-extract built
  with `db2sql` sets it when the environment does not (`db2_enabled.go`);
  `TRNG_ALT2`, `TRNG_HW` and `TRNG_FIPS` were worse.

## The installer we do not call

`go_ibm_db` ships `installer/setup.go`, which downloads IBM's clidriver over
HTTP and unpacks it. It is `package main` and is not imported by the driver
package, so `go build -tags db2sql` never runs it — a build that quietly fetched
a licensed IBM binary is the outcome this policy exists to prevent. If you
choose to run it yourself, you are accepting IBM's licence on your own machine,
which is exactly where that decision belongs.

## What CI covers

`.github/workflows/ci.yml` builds and tests the untagged, pure-Go path and the
`odbcsql` one, with psqlodbc. It does not build `db2sql`: no CI runner has the
IBM CLI driver, and adding it would mean accepting IBM's licence in the
workflow. That variant is verified on a host that has the driver.
