# Running DB2 against Artio Ingest

DB2 works. It took three attempts, and each failure looked like something it
was not, so this records what is actually required.

## The container

The image is amd64-only — IBM publishes no arm64 manifest — so on Apple
Silicon it runs emulated. That is functional and slow.

    docker run -d --name artio-db2 --platform linux/amd64 --privileged=true \
      -e LICENSE=accept -e DB2INSTANCE=db2inst1 -e DB2INST1_PASSWORD=<pw> \
      -e DBNAME=EMRDB -e SAMPLEDB=false -p 55545:50000 \
      icr.io/db2_community/db2

`privileged` is not optional: DB2 creates its instance through shared memory
and semaphores and fails without it. `SAMPLEDB=false` skips work nobody needs.

**First boot takes 10-15 minutes emulated**, and the log fills with stack
traces and `cannot access` messages while the instance is being created. They
are not errors in the sense they appear to be. Wait for the database to answer
rather than for the log to look calm:

    until docker exec artio-db2 su - db2inst1 -c "db2 connect to EMRDB" \
      >/dev/null 2>&1; do sleep 20; done

I abandoned a working container after six minutes because the log looked
fatal.

## The driver

artio-extract's DB2 support is behind the `db2sql` build tag because it needs
CGO and IBM's CLI driver. The driver is the operator's to install and is
not bundled with Artio Ingest — see [native-drivers.md](native-drivers.md) for why,
and for the ODBC equivalent. IBM does publish an arm64 macOS build, which is
easy to miss. public.dhe.ibm.com refuses scripted downloads, so take it from
IBM's own driver repository at the commit the platform pins (v12.1.4), and
check it:

    curl -fsSLO https://raw.githubusercontent.com/ibmdb/db2drivers/\
    357e6081de0b2f794f18b5490e6cab6b1b84340a/clidriver/macarm64_odbc_cli.tar.gz
    echo "188adacc6a6efd2381f5315bac16b42f0c719ea8c2fce0a1f7a8950e68f84011  macarm64_odbc_cli.tar.gz" |
      shasum -a 256 -c -
    tar xzf macarm64_odbc_cli.tar.gz -C ~/.artio/

(`ARTIO_WITH_DB2=1 ./setup.sh` in the platform demo does this for you.)

Then build:

    CGO_ENABLED=1 \
      CGO_CFLAGS="-I$HOME/.artio/clidriver/include" \
      CGO_LDFLAGS="-L$HOME/.artio/clidriver/lib -ldb2" \
      go build -tags db2sql -o ~/.artio/bin/artio-extract ./cmd/artio-extract

One more step on macOS, and it is the one that wastes an afternoon. The
library's install name is a bare `libdb2.dylib`, so dyld searches the default
paths and ignores any rpath — an rpath only applies to dependencies recorded as
`@rpath/...`. Setting `DYLD_LIBRARY_PATH` does not rescue it either, because
macOS strips `DYLD_*` from the environment when spawning a subprocess, so the
binary works from a shell and fails the moment artio-ingest-api runs it. Point the
dependency at the library directly:

    install_name_tool -change libdb2.dylib \
      $HOME/.artio/clidriver/lib/libdb2.dylib ~/.artio/bin/artio-extract

After that it needs no environment at all.

## The DSN

DB2 takes a keyword DSN, not a URL:

    HOSTNAME=localhost;PORT=55545;DATABASE=EMRDB;UID=db2inst1;PWD=<pw>;

## Dialect differences that bite

**Primary key columns must be declared `NOT NULL`.** Postgres, MySQL and SQL
Server imply it; DB2 rejects the CREATE with `SQL0542N`. A loader that only
checks stdout for syntax errors sails straight past it and reports tables it
did not create.

**Row limits are `FETCH FIRST n ROWS ONLY`**, not `LIMIT`. Handled in
sqlextract.Sample, chosen from the driver in use.

**Identifiers fold to upper case**, as in Oracle. Merge keys resolve
case-insensitively, so a contract naming `patient_id` matches a column
extracted as `PATIENT_ID`.

## What it is not

Accio reached DB2 over JDBC through Spark. That path does not transfer here —
Artio Ingest is Go and has no JVM — so the CLI driver above is the requirement, not
an alternative to something simpler.
