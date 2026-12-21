# The connections file and the catalogs file

One environment keeps two files that Artio Run (artio-run), the Ingest API
(artio-ingest-api) and artio-etl all read:

| File | Given by | Read by |
|---|---|---|
| connections file | `-connections-file` or `ARTIO_CONNECTIONS_FILE` (artio-etl `--connections-file`) | artio-run (reverse pipelines), artio-etl |
| catalogs file | `-catalogs-file` or `ARTIO_CATALOGS_FILE` (artio-etl `--catalogs-file`) | artio-run, artio-ingest-api, artio-etl |

Both files are Artio's own configuration, so they are read strictly. A key
that is not listed below is refused before anything runs, and the error
names the entry and the key (`connections entry "events": unknown key
"egres"`). A misspelled `tls` or `egress` is an error, never a setting that
is quietly left out.

The lists below are the whole schema. The same lists are kept as data in
[`config-keys.json`](config-keys.json): the tests in artio-run and
artio-ingest-api compare their own tables with that file, and artio-etl
keeps a copy of it, so the three readers accept exactly the same keys.

## Connections file

```json
{
  "connections": {
    "settlement_pg": { "url": "postgres://db.internal:5432/settle", "propertiesRef": {"password": "vault:kv/settle#password"}, "egress": "permitted" },
    "events":        { "driver": "kafka", "properties": {"brokers": "k1:9093,k2:9093", "tls": "true", "sasl_mechanism": "SCRAM-SHA-512", "username": "artio"}, "propertiesRef": {"password": "vault:kv/events#password"} }
  }
}
```

**Top level.** One key, `connections`: an object from a connection's name to
its entry.

**An entry.**

| Key | Meaning |
|---|---|
| `url` | The connection's address in the system's own form (`postgres://`, `oracle://`, `kafka://`, `sftp://`, ...). |
| `urlRef` | The address as a secret reference (`env:`, `file:`, `vault:`, `awssm:`, `azkv:`); it wins over `url`. |
| `driver` | `kafka`, `file` or `sftp` for a delivery; for a database, the driver name the engine reads it with (artio-etl's Spark engine takes a JDBC class name). May be left out for a database. |
| `properties` | The driver's settings; see below. String values. |
| `propertiesRef` | The same settings as secret references, resolved at run time; a key here wins over the same key in `properties`. |
| `basePath` | A `file` or `sftp` connection's root directory. |
| `egress` | `protected` or `permitted`: what this connection may receive. Left out, it is not stated (see artio-run's README, egress in reverse). Any other value is refused. |

**Properties, by driver.** For the drivers Artio implements itself, the
properties are a closed list. Each key may be given in `properties` or in
`propertiesRef`; any other key is refused.

| `driver` | Accepted properties |
|---|---|
| `kafka` | `brokers`, `tls`, `tls_ca`, `sasl_mechanism`, `username`, `password`, `transaction_timeout`, `delivery_timeout` |
| `file` | `file_mode` |
| `sftp` | `user`, `password`, `private_key`, `private_key_passphrase`, `known_hosts`, `file_mode` |

For a database or a change-data-capture source (any other `driver`, or none)
the properties are that system's own client settings and are handed to its
driver as given (`user`, `password`, `sslmode`, `ssl`, `httpPath`, `token`,
`serverId`, JDBC properties, ...). Which of them a database accepts is the
database driver's to say; the entry's own keys above are still checked.

## Catalogs file

```json
{
  "bank-lake": { "kind": "rest", "warehouse": "s3://lake/wh", "access": "readwrite",
                 "properties": {"uri": "https://catalog.internal:8181"},
                 "propertiesRef": {"credential": "vault:kv/lake#credential"},
                 "egress": "permitted", "also": ["bank-lake-dr"] }
}
```

**Top level.** An object from a catalog's name to its entry.

**An entry.**

| Key | Meaning |
|---|---|
| `kind` | The catalog type (`rest`, `glue`, `unity`, `biglake`, `hive`, `sql`, ...). Each engine refuses a kind it does not offer. |
| `warehouse` | The catalog's warehouse. |
| `access` | `read` (the default) or `readwrite`. Any other value is refused. |
| `properties` | The Iceberg catalog and FileIO properties (`uri`, `credential`, `s3.*`, `gcs.*`, `adls.*`, ...), handed to the catalog client. |
| `propertiesRef` | The same properties as secret references. |
| `landing` | Where a load writes its files (artio-run); artio-etl accepts and ignores it. |
| `also` | Further catalogs every load into this one is committed into as well (artio-run); artio-etl accepts and ignores it. |
| `egress` | `protected` or `permitted`: what this lake may receive. artio-run reads it for the lake a load lands in; artio-etl delivers revealed columns to a lake table or dead-letter target only when its catalog's entry says `permitted`. Any other value is refused. |

**Checked properties.** The properties are the customer's catalog settings
and are passed through, with one that Artio reads itself:

| Property | Accepted values |
|---|---|
| `rest.tls.skip-verify` | `true` or `false`, in any case, in `properties` only (it is a setting, not a secret, and a run must be able to see it to record it). Anything else is refused: a malformed value never decides how the catalog's certificate is checked. |

`rest.tls.skip-verify` set to `true` is the catalog owner's choice and is
honoured, but it is said: artio-run warns at validate and at run and
records each such catalog in the run's evidence (`run.json`,
`catalog_tls`), and artio-load warns on stderr and records
`"catalog_tls": "skip-verify"` in its ingest manifest. artio-load applies
the same check to properties that reach it any other way (an inline
contract catalog's `props_ref`, `-catalog-props`).
