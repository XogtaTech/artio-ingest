// The generic sql command: raw extraction from any supported engine via
// database/sql, serial or range-partitioned parallel, with optional
// watermark-bounded incremental extraction. DB2 is the one driver behind a
// build tag (CGO); everything else is pure Go and always available.
package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"flag"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/go-sql-driver/mysql"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/sqlextract"
)

// friendly name -> database/sql driver name.
var driverMap = map[string]string{
	"postgres": "pgx", "postgresql": "pgx",
	"mysql": "mysql", "mariadb": "mysql",
	"sqlserver": "sqlserver", "mssql": "sqlserver",
	"oracle": "oracle",
	"db2":    "go_ibm_db",
	"sybase": "tds", "ase": "tds",
	// sqlite is a real source, not only a test fixture: the authoring API has
	// always been able to sample one, and a contract for it validated happily
	// and then failed at execution because nothing here could open it.
	"sqlite": "sqlite", "sqlite3": "sqlite",
	"odbc": "odbc", // generic escape hatch (Teradata, Netezza, ...) — build tag odbcsql
}

func runSQL(args []string) int {
	fs := flag.NewFlagSet("sql", flag.ExitOnError)
	driver := fs.String("driver", "", "postgres | mysql | mariadb | sqlserver | oracle | sybase | sqlite | db2 (-tags db2sql) | odbc (-tags odbcsql)")
	dsn := fs.String("dsn", "", "connection string (default ${PARQ_DSN} when PARQ_DSN_FILE is set); "+
		"each ${NAME} in it is read from the owner-only file NAME_FILE names, and a password "+
		"written into the flag is refused, since a command line is public")
	query := fs.String("query", "", "extraction SQL (source-side predicates welcome)")
	tableFlag := fs.String("from-table", "", "shorthand: SELECT * FROM <table>")
	out := fs.String("out", "", "output Parquet path (a directory when -parallel > 1)")
	label := fs.String("table", "", "table label for the manifest")
	description := fs.String("description", "", "what this pipeline is for; carried into the manifest for lineage")
	resolveChain := addChainFlags(fs)
	manifestPath := fs.String("manifest", "", "manifest output path (default: <out>.manifest.json)")
	batch := fs.Int("batch", 10000, "rows per Parquet write batch")
	parallel := fs.Int("parallel", 1, "parallel range-partitioned readers (requires -partition-column)")
	partCol := fs.String("partition-column", "", "column to partition on")
	splitStrategy := fs.String("split-strategy", "",
		"force the split: range | ntile | pagination (default: chosen from the column)")
	wmCol := fs.String("watermark-column", "", "monotonic non-NULL column; bounds this run at its current MAX and records it in the manifest")
	since := fs.String("since-manifest", "", "previous manifest whose recorded watermark becomes this run's lower bound (exclusive)")
	// The same lower bound, given directly. The watermark is a fact about how
	// far the source has been read, and it now lives on the destination table
	// rather than in a file beside the last run — see artio-load's
	// WatermarkValueProp. What arrives here is the (column, value) pair the
	// table recorded, so the orchestrator can carry it across from a
	// destination this binary never opens.
	sinceColumn := fs.String("since-watermark-column", "", "watermark column of the lower bound, when not taking it from a manifest")
	sinceValue := fs.String("since-watermark-value", "", "watermark value of the lower bound (exclusive)")
	schemaOnly := fs.Bool("schema-only", false, "print the manifest schema as JSON and exit (reads no rows)")
	addSpec := fs.String("add", "", "constant columns as name:type=value[,...] (contract schema.added): the business day a control file named, stamped on every row")
	var mirrors repeatable
	fs.Var(&mirrors, "mirror", "a further location every shard is written to, in the same pass; repeatable")
	sampleRows := fs.Int("sample", 0, "print N rows as JSON and exit, for the authoring UI")
	listTables := fs.Bool("list-tables", false,
		"print the readable tables as JSON and exit, for the authoring UI")
	describeKeys := fs.Bool("describe-keys", false,
		"print each table's primary key, unique keys, identity, rowversion and NOT NULL "+
			"columns as JSON and exit, for the authoring UI (narrow with -schema / -from-table)")
	keysSchema := fs.String("schema", "", "with -describe-keys: only this schema")
	shardBytes := fs.Int64("shard-bytes", 0,
		"roll to a new output file at about this many bytes (default 128MB). "+
			"With a remote -out each shard leaves as it completes, so nothing "+
			"accumulates locally")
	bulk := fs.Bool("bulk", false,
		"read through the engine's bulk path where it has one (Postgres COPY "+
			"binary); same query, same rows, fewer conversions on the wire")
	dqSpec := addDQFlag(fs)
	tokSpec := addTokenizeFlag(fs)
	tokWorkers := addTokenizeWorkersFlag(fs)
	vaultConc := addVaultConcurrencyFlag(fs)
	keyringConc := addKeyringConcurrencyFlag(fs)
	vaultWindow := addVaultWindowFlag(fs)
	applyPipelineFlags := addPipelineFlags(fs)
	if !parseFlags(fs, args) {
		return 2
	}
	link, err := resolveChain()
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	applyPipelineFlags()
	*dsn = defaultDSN(*dsn)

	// Checked here, before a connection is opened: a value that is not a column
	// name will not become one, and there is no reason to hand credentials to a
	// server first.
	//
	// The column goes into the predicate bare — there is nowhere to quote it
	// that works across all six dialects — and it arrives from the destination
	// table's properties, the same place the watermark value does. Through
	// artio-run it is already cross-checked against the contract's declared
	// column, which is a real protection and a coincidental one: it exists to
	// catch disagreement rather than attack, and it does nothing when this tool
	// is driven directly or when a contract declares no column. A value that
	// decides part of a query is worth checking where it is used.
	//
	// -partition-column joins them for the same reason and was missed the
	// first time: it reaches four SQL sites in splitter.go and parallel.go
	// exactly as bare as the other two, and the contract path that pins it to
	// a real column is the path that was already not the concern.
	for _, col := range []string{*sinceColumn, *wmCol, *partCol} {
		if col == "" {
			continue
		}
		if err := validIdentifier(col); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 2
		}
	}

	if *schemaOnly || *sampleRows > 0 || *listTables || *describeKeys {
		if *driver == "" || *dsn == "" {
			fmt.Fprintln(os.Stderr, "sql -schema-only/-sample/-list-tables/-describe-keys requires -driver and -dsn")
			return 2
		}
	} else if *driver == "" || *dsn == "" || *out == "" {
		fmt.Fprintln(os.Stderr, "sql requires -driver, -dsn and -out")
		return 2
	}
	if !*listTables && !*describeKeys && (*query == "") == (*tableFlag == "") {
		fmt.Fprintln(os.Stderr, "sql requires exactly one of -query or -from-table")
		return 2
	}
	if strings.EqualFold(*driver, "teradata") {
		fmt.Fprintln(os.Stderr, `no viable pure-Go Teradata driver exists (the vendor's GoSQL
driver is an unsupported Go plugin locked to Go 1.14.6). Options:
  - online:  -driver odbc with the Teradata ODBC driver (build with -tags odbcsql)
  - bulk:    FastExport/TPT export files decoded via the artio-decode path (roadmap)`)
		return 2
	}
	drv, ok := driverMap[strings.ToLower(*driver)]
	if !ok {
		fmt.Fprintf(os.Stderr, "unknown driver %q (supported: postgres, mysql, sqlserver, oracle, db2, sybase, odbc)\n", *driver)
		return 2
	}
	if drv == "odbc" && !odbcAvailable {
		fmt.Fprintln(os.Stderr, "this binary was built without ODBC support; rebuild with: go build -tags odbcsql ./cmd/artio-extract (requires unixODBC/system ODBC + the engine's ODBC driver; see docs/native-drivers.md)")
		return 2
	}
	if drv == "go_ibm_db" && !db2Available {
		fmt.Fprintln(os.Stderr, "this binary was built without DB2 support; rebuild with: go build -tags db2sql ./cmd/artio-extract (requires IBM's CLI driver; see docs/native-drivers.md)")
		return 2
	}
	connDSN, err := resolveDSN(*driver, *dsn)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	if *listTables {
		return sqlListTables(drv, connDSN)
	}
	if *describeKeys {
		return sqlDescribeKeys(drv, connDSN, *keysSchema, *tableFlag)
	}
	if *schemaOnly {
		return sqlSchemaOnly(drv, connDSN, *query, *tableFlag)
	}
	if *sampleRows > 0 {
		return sqlSample(drv, connDSN, *query, *tableFlag, *sampleRows)
	}
	if *manifestPath == "" {
		*manifestPath = *out + ".manifest.json"
	}

	q := *query
	if q == "" {
		q = "SELECT * FROM " + *tableFlag
		if *label == "" {
			*label = *tableFlag
		}
	}

	db, err := openSQL(drv, connDSN)
	if err != nil {
		fmt.Fprintf(os.Stderr, "open: %v\n", err)
		return 1
	}
	defer db.Close()
	if err := db.Ping(); err != nil {
		fmt.Fprintf(os.Stderr, "connect: %v\n", err)
		return 1
	}

	// ── Watermark bounds (incremental extraction) ────────────────────
	// Lower bound comes from a previous manifest's recorded watermark
	// (exclusive); upper bound is this run's MAX, computed BEFORE the
	// extract so rows arriving mid-run fall into the NEXT window.
	var lower, upper string
	var haveLower, haveUpper bool
	var kind sqlextract.BoundKind
	effCol := *wmCol
	if *since != "" && *sinceColumn != "" {
		fmt.Fprintln(os.Stderr, "give -since-manifest or -since-watermark-column, not both")
		return 1
	}
	if *sinceColumn != "" {
		if effCol == "" {
			effCol = *sinceColumn
		} else if !strings.EqualFold(effCol, *sinceColumn) {
			fmt.Fprintf(os.Stderr, "watermark column mismatch: -watermark-column %s vs -since-watermark-column %s\n",
				effCol, *sinceColumn)
			return 1
		}
		lower, haveLower = *sinceValue, true
	}
	if *since != "" {
		pm, err := manifest.Load(*since)
		if err != nil {
			fmt.Fprintf(os.Stderr, "read since-manifest: %v\n", err)
			return 1
		}
		if pm.Watermark == nil {
			fmt.Fprintf(os.Stderr, "since-manifest %s records no watermark\n", *since)
			return 1
		}
		if effCol == "" {
			effCol = pm.Watermark.Column
		} else if !strings.EqualFold(effCol, pm.Watermark.Column) {
			fmt.Fprintf(os.Stderr, "watermark column mismatch: -watermark-column %s vs manifest %s\n", effCol, pm.Watermark.Column)
			return 1
		}
		lower, haveLower = pm.Watermark.Value, true
	}
	if effCol != "" {
		v, valid, k, err := sqlextract.MaxValue(db, q, sqlextract.QuoteIdent(drv, effCol))
		kind = k
		if err != nil {
			fmt.Fprintf(os.Stderr, "watermark max: %v\n", err)
			return 1
		}
		if valid && haveLower && drv == "mysql" {
			// Held back from a repeated hour (sqlextract.MaxValue), the bound
			// can be before the last one: nothing to read yet, and the
			// watermark stays.
			last, ok := sqlextract.WallTime(lower)
			if now, isTime := sqlextract.WallTime(v); ok && isTime && now.Before(last) {
				v = lower
			}
		}
		if valid {
			upper, haveUpper = v, true
		} else if haveLower {
			fmt.Fprintln(os.Stderr, "no rows at or below any watermark; nothing to extract")
		}
	}
	effQ := q
	if haveLower || haveUpper {
		var conds []string
		if haveLower {
			lit, err := watermarkBound(drv, lower, kind)
			if err != nil {
				fmt.Fprintln(os.Stderr, err)
				return 2
			}
			conds = append(conds, fmt.Sprintf("%s > %s", sqlextract.QuoteIdent(drv, effCol), lit))
		}
		if haveUpper {
			lit, err := watermarkBound(drv, upper, kind)
			if err != nil {
				fmt.Fprintln(os.Stderr, err)
				return 2
			}
			conds = append(conds, fmt.Sprintf("%s <= %s", sqlextract.QuoteIdent(drv, effCol), lit))
		}
		effQ = fmt.Sprintf("SELECT * FROM (%s) artio_extract_w WHERE %s", q, strings.Join(conds, " AND "))
	}

	// Built before a single row is read: a contract that declares protection
	// this run cannot apply must fail before it touches the source, not after
	// it has written a file somebody has to remember to delete.
	// One pipeline per range partition, each with its own transform workers,
	// so the budget is sized for all of them together; vaultBudget's cap still
	// bounds what one process puts on a vault.
	lanes := transformWorkers() * max(*parallel, 1)
	stage, err := buildStage(*tokSpec, *label, *tokWorkers,
		vaultBudget(*vaultConc, lanes), keyringBudget(*keyringConc, lanes), *vaultWindow)
	if err != nil {
		fmt.Fprintf(os.Stderr, "tokenize: %v\n", err)
		return 2
	}
	// validate then tokenize: the checks describe what the source is supposed
	// to contain, so they have to see it before anything alters it.
	validate, err := buildValidate(*dqSpec)
	if err != nil {
		fmt.Fprintf(os.Stderr, "dq: %v\n", err)
		return 2
	}
	stages := assembleStages(validate, stage)
	added, err := parseAdded(*addSpec)
	if err != nil {
		fmt.Fprintf(os.Stderr, "sql: -add: %v\n", err)
		return 2
	}
	var extractOpts []sqlextract.Option
	// The dialect, so an identifier it would fold away is quoted where it
	// reaches a query (sqlextract.QuoteIdent).
	extractOpts = append(extractOpts, sqlextract.WithDialect(drv))
	if len(added) > 0 {
		cols := make([]sqlextract.AddedColumn, len(added))
		for i, a := range added {
			cols[i] = sqlextract.AddedColumn{Name: a.Name, Type: a.Type, Value: a.Value}
		}
		extractOpts = append(extractOpts, sqlextract.WithAdded(cols))
	}
	if len(mirrors) > 0 {
		extractOpts = append(extractOpts, sqlextract.WithMirrors(mirrors))
	}

	m := manifest.New("sql", *label)
	m.Description = *description
	m.Source.Driver = strings.ToLower(*driver)
	m.Source.DSN = sanitizeDSN(*driver, *dsn) // pre-expansion form, secrets masked
	m.Source.Query = effQ
	if haveUpper {
		m.Watermark = &manifest.Watermark{Column: effCol, Value: upper}
	}

	finish := func(rows int, parts []manifest.Part, fields []manifest.Field, sumBytes int64, combined string) int {
		m.Schema.Fields = fields
		m.Schema.Fingerprint = manifest.Fingerprint(fields)
		m.Output.Path, m.Output.Bytes, m.Output.Rows, m.Output.SHA256 = *out, sumBytes, rows, combined
		m.Output.Parts = parts
		m.Output.Mirrors = mirrors
		recordTokenization(m, stage)
		dqFailed := recordDQ(m, validate)
		if err := m.Finalize(*manifestPath, link); err != nil {
			fmt.Fprintf(os.Stderr, "write manifest: %v\n", err)
			return 1
		}
		fmt.Printf("artio-extract: %d rows -> %s (%d bytes)\nmanifest: %s\n", rows, *out, sumBytes, *manifestPath)
		if dqFailed {
			fmt.Fprintln(os.Stderr, "artio-extract: data quality rules failed; nothing was handed on")
			return 1
		}
		return 0
	}

	if *bulk && *parallel > 1 {
		// One COPY is one statement and one MVCC view; N range queries are N
		// views and can read a torn picture. Offering both together would let
		// somebody ask for consistency and parallelism and get neither.
		fmt.Fprintln(os.Stderr,
			"-bulk and -parallel are exclusive: one COPY is a single consistent "+
				"read, and a parallel read is one query per range")
		return 2
	}
	if *parallel > 1 && strings.Contains(*out, "://") && !strings.HasPrefix(*out, "file://") {
		// The parallel read writes one file per range into a local directory
		// and hashes them from disk. Given an object-store URI it used to
		// create a directory literally named "s3:" under the working
		// directory, report the URI as the destination, and deliver nothing.
		fmt.Fprintln(os.Stderr,
			"-parallel writes a local directory and cannot deliver to "+*out+
				"; drop -parallel (the sharded read streams each shard to the object store) "+
				"or extract to a local -out and ship it")
		return 2
	}
	if *parallel > 1 {
		if *manifestPath == *out+".manifest.json" {
			*manifestPath = filepath.Join(*out, "manifest.json")
		}
		total, parts, fields, err := sqlextract.ExtractParallel(
			db, effQ, *partCol, *out, *parallel, *batch,
			sqlextract.Strategy(*splitStrategy), stages, extractOpts...)
		if err != nil {
			fmt.Fprintf(os.Stderr, "extract: %v\n", err)
			return 1
		}
		var mparts []manifest.Part
		var sum int64
		for _, p := range parts {
			digest, size, err := manifest.FileSHA256(p.Path)
			if err != nil {
				fmt.Fprintf(os.Stderr, "hash part: %v\n", err)
				return 1
			}
			mparts = append(mparts, manifest.Part{Path: p.Path, Bytes: size, SHA256: digest, Rows: p.Rows, Query: p.Query})
			sum += size
		}
		return finish(total, mparts, fields, sum, manifest.CombinedDigest(mparts))
	}

	var rows int
	var fields []manifest.Field
	var shards []pipeline.Shard
	if *bulk {
		if err := bulkAvailable(drv); err != nil {
			return 2
		}
		if len(added) > 0 {
			fmt.Fprintln(os.Stderr, "sql: -add is not supported with -bulk")
			return 2
		}
		rows, fields, err = bulkRead(context.Background(), db, effQ, *out, *batch, stages)
	} else {
		rows, fields, shards, err = sqlextract.ExtractSharded(
			db, effQ, *out, *batch, *shardBytes, stages, extractOpts...)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "extract: %v\n", err)
		return 1
	}
	// The shards are already measured and digested: they were hashed on the way
	// past, so nothing is read back — which for a remote shard would mean
	// downloading what was just uploaded.
	if len(shards) > 0 {
		parts := make([]manifest.Part, 0, len(shards))
		var total int64
		for _, sh := range shards {
			parts = append(parts, manifest.Part{
				Path: sh.Name, Bytes: sh.Bytes, SHA256: sh.SHA256,
				Rows: int(sh.Rows), Query: effQ,
			})
			total += sh.Bytes
		}
		if len(parts) == 1 {
			// One shard is the ordinary case and should look exactly as it did
			// before: a single output, no parts list.
			return finish(rows, nil, fields, total, parts[0].SHA256)
		}
		return finish(rows, parts, fields, total, manifest.CombinedDigest(parts))
	}

	if len(shards) == 0 && rows == 0 {
		// Nothing qualified — the ordinary outcome of an incremental window
		// with no new rows. The writer leaves no file for an empty extract,
		// so there is nothing to hash; the manifest records zero rows and
		// the schema, and the load treats it as the no-op it is.
		return finish(0, nil, fields, 0, "")
	}
	digest, size, err := manifest.FileSHA256(*out)
	if err != nil {
		fmt.Fprintf(os.Stderr, "hash output: %v\n", err)
		return 1
	}
	return finish(rows, nil, fields, size, digest)
}

func sqlEscape(s string) string { return strings.ReplaceAll(s, "'", "''") }

var (
	// Quoted values first: libpq's keyword/value form allows
	// password='a secret' and password="a secret", and the unquoted pattern
	// below stops at the first space — which masked `password='my` and left
	// ` secret'` in the manifest.
	dsnKVSingle = regexp.MustCompile(`(?i)\b(password|passwd|pwd|secret|token)\s*=\s*'(?:[^'\\]|\\.)*'`)
	dsnKVDouble = regexp.MustCompile(`(?i)\b(password|passwd|pwd|secret|token)\s*=\s*"(?:[^"\\]|\\.)*"`)
	dsnKV       = regexp.MustCompile(`(?i)\b(password|passwd|pwd|secret|token)\s*=\s*[^;\s]*`)
	// ODBC and Db2 connection strings: a value runs to the next semicolon,
	// spaces included, or is a {braced} one that may hold semicolons.
	dsnKVSemicolon = regexp.MustCompile(`(?i)\b(password|passwd|pwd|secret|token)\s*=\s*(?:\{(?:[^}]|\}\})*\}|[^;]*)`)
	// The userinfo forms are not matched by a pattern any more; see
	// maskUserInfo, which has to find the *last* at-sign rather than the
	// first.
)

// sanitizeDSN masks credentials before the DSN enters the manifest.
//
// Covers the four shapes this extractor is given: keyword/value
// (password=..., PWD=...), the same with a quoted value that may contain
// spaces, URL userinfo (scheme://user:pass@host), and the native MySQL form
// (user:pass@tcp(host)/db), which carries no scheme and was missed entirely.
//
// Masking more than strictly necessary is the safe direction here: a manifest
// is a record, not a credential store, and an over-masked connection string
// costs a reader nothing while an under-masked one is a password in a file
// that gets copied around.
func sanitizeDSN(driver, dsn string) string {
	switch strings.ToLower(driver) {
	case "odbc", "db2", "go_ibm_db":
		out := dsnKVSemicolon.ReplaceAllString(dsn, "$1=***")
		return maskUserInfo(driver, out, out != dsn)
	}
	out := dsnKVSingle.ReplaceAllString(dsn, "$1=***")
	out = dsnKVDouble.ReplaceAllString(out, "$1=***")
	out = dsnKV.ReplaceAllString(out, "$1=***")

	// A DSN that named its password as a keyed field has said what format it
	// is in — the key is the format's own syntax, not something a password can
	// spell by accident — and that form has no userinfo to mask.
	return maskUserInfo(driver, out, out != dsn)
}

// maskUserInfo masks the password in a DSN that carries one in its userinfo:
//
//	scheme://user:password@host/db
//	user:password@tcp(host:3306)/db      (the native MySQL form, no scheme)
//
// Which of those a DSN is, is decided by the driver it will be handed to and
// then confirmed by that driver's own parser — not by looking for punctuation.
// Guessing from punctuation is what this used to do, and a password is made of
// punctuation: "://" anywhere in the string was read as a scheme delimiter, so
// the password "proto://TAIL_SECRET" in
//
//	audit:proto://TAIL_SECRET@tcp(127.0.0.1:3306)/db
//
// made the whole DSN look like a URL whose authority began after the password.
// The user and password then appeared to be on opposite sides of the delimiter,
// there was no "user:password" pair left to find, and the DSN went into the
// manifest whole. Every character of that guess is under the control of whoever
// chose the password, which is the wrong way round for a redaction.
//
// A DSN the driver's parser rejects is a DSN whose password cannot be located,
// and the answer there is to publish none of it. What is lost is a field in a
// record; what is kept is a credential.
func maskUserInfo(driver, dsn string, keyedPassword bool) string {
	if !strings.Contains(dsn, "@") {
		// No userinfo shape at all, so nothing here to mask. This is also what
		// keeps an unexpanded reference — "${PARQ_DSN}" — legible in the
		// manifest instead of redacted for being unparseable.
		return dsn
	}
	// Whichever name the DSN was labelled with — the friendly one a contract
	// uses or the database/sql one — the format is the one its driver reads.
	name := strings.ToLower(driver)
	if resolved, ok := driverMap[name]; ok {
		name = resolved
	}
	switch name {
	case "mysql":
		cfg, err := mysql.ParseDSN(dsn)
		if err != nil {
			return unparseableDSN(driver)
		}
		if cfg.Passwd == "" {
			return dsn
		}
		cfg.Passwd = "***"

		return cfg.FormatDSN()

	default:
		// Every other driver this build registers takes either a URL or a
		// keyword/value string. A keyword/value string has no userinfo — its
		// password is a named field, which the substitutions above have
		// already masked — so only the URL shape is left to handle here.
		u, err := url.Parse(dsn)
		if err != nil || u.Scheme == "" || u.Host == "" {
			// Not the URL form. A scheme with no host is the giveaway: "u:" in
			// "u:TAIL@SECRET@host/db" parses as a scheme and the rest as an
			// opaque blob, inside which no parser here can find a password.
			if keyedPassword {
				return dsn // keyword/value, and its password is already masked
			}

			return unparseableDSN(driver)
		}
		if u.User == nil {
			return dsn
		}
		if _, ok := u.User.Password(); !ok {
			return dsn // a user and no password
		}
		// url.String percent-encodes what it puts in the userinfo, so "***"
		// would come back as "%2A%2A%2A" — a redaction nobody recognises as
		// one. The mask goes in as a token that survives encoding unchanged
		// and is swapped back afterwards.
		u.User = url.UserPassword(u.User.Username(), passwordSentinel)

		return strings.Replace(u.String(), passwordSentinel, "***", 1)
	}
}

// passwordSentinel stands in for the password across URL re-encoding. It has
// to be made only of characters url.String leaves alone.
const passwordSentinel = "artioRedactedPassword" // #nosec G101 -- not a credential: a placeholder maskUserInfo puts in the DSN's password slot and replaces with *** before returning

// unparseableDSN is what the manifest records in place of a DSN whose
// credentials could not be located.
func unparseableDSN(driver string) string {
	return fmt.Sprintf("<redacted: this %s DSN did not parse, so its password could not be found>",
		strings.ToLower(driver))
}

// sqlSchemaOnly prints the schema exactly as the run manifest will report it.
//
// The work is in sqlextract.Schema, beside the classifier that produces the
// types, so the authoring UI and the extractor cannot drift apart.
func sqlSchemaOnly(drv, dsn, query, table string) int {
	db, err := openSQL(drv, dsn)
	if err != nil {
		fmt.Fprintf(os.Stderr, "open %s: %v\n", drv, err)
		return 1
	}
	defer db.Close()

	stmt := query
	if stmt == "" {
		stmt = "SELECT * FROM " + table
	}
	fields, err := sqlextract.Schema(context.Background(), db, stmt)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}

	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	if err := enc.Encode(map[string]any{
		"fields":      fields,
		"fingerprint": manifest.Fingerprint(fields),
	}); err != nil {
		fmt.Fprintf(os.Stderr, "encode schema: %v\n", err)
		return 1
	}
	return 0
}

// sqlSample prints a bounded sample plus the schema, so the authoring UI can
// classify without a database driver of its own.
func sqlSample(drv, dsn, query, table string, limit int) int {
	db, err := openSQL(drv, dsn)
	if err != nil {
		fmt.Fprintf(os.Stderr, "open %s: %v\n", drv, err)
		return 1
	}
	defer db.Close()

	stmt := query
	if stmt == "" {
		stmt = "SELECT * FROM " + table
	}
	ctx := context.Background()

	fields, err := sqlextract.Schema(ctx, db, stmt)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	cols, rows, err := sqlextract.Sample(ctx, db, stmt, limit)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}

	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	if err := enc.Encode(map[string]any{
		"columns":     cols,
		"rows":        rows,
		"fields":      fields,
		"fingerprint": manifest.Fingerprint(fields),
	}); err != nil {
		fmt.Fprintf(os.Stderr, "encode sample: %v\n", err)
		return 1
	}
	return 0
}

// sqlListTables prints what the connection's user can read, so a pipeline can be
// pointed at a table without someone already knowing its name.
//
// Enumerating a catalog is a separate privilege from reading a table, and
// plenty of production accounts have the second without the first. The failure
// is reported plainly so the caller can offer a text box instead of treating an
// unlistable database as an unusable one.
func sqlListTables(driver, dsn string) int {
	db, err := openSQL(driver, dsn)
	if err != nil {
		fmt.Fprintf(os.Stderr, "open: %v\n", err)
		return 1
	}
	defer db.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	tables, err := sqlextract.Tables(ctx, db)
	if err != nil {
		fmt.Fprintf(os.Stderr, "%v\n", err)
		return 1
	}
	out := make([]map[string]string, 0, len(tables))
	for _, t := range tables {
		out = append(out, map[string]string{
			"schema": t.Schema, "name": t.Name,
			"kind": t.Kind, "qualified": t.Qualified(),
		})
	}
	if err := json.NewEncoder(os.Stdout).Encode(map[string]any{"tables": out}); err != nil {
		fmt.Fprintf(os.Stderr, "encode tables: %v\n", err)
		return 1
	}
	return 0
}

// sqlDescribeKeys prints what each table declares about its own identity —
// primary and unique keys, identity and rowversion columns, NOT NULL columns —
// so the authoring API can propose a key and a delta column rather than ask
// for them. Like -list-tables it reads only the catalog, and a failure (often
// a missing catalog privilege) is reported plainly for the caller to fall back
// on asking.
func sqlDescribeKeys(driver, dsn, schema, table string) int {
	db, err := openSQL(driver, dsn)
	if err != nil {
		fmt.Fprintf(os.Stderr, "open: %v\n", err)
		return 1
	}
	defer db.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	keys, err := sqlextract.Keys(ctx, db, schema, table)
	if err != nil {
		fmt.Fprintf(os.Stderr, "%v\n", err)
		return 1
	}
	if err := json.NewEncoder(os.Stdout).Encode(map[string]any{
		"tables": keys, "dialect": sqlextract.Dialect(db),
	}); err != nil {
		fmt.Fprintf(os.Stderr, "encode keys: %v\n", err)
		return 1
	}
	return 0
}

// openSQL opens and pings, falling back to the previous credential across
// a rotation.
//
// artio-run resolves the contract's dsn_ref and, when the secrets backend
// still holds the version before the last rotation, hands it over in
// PARQ_DSN_PREVIOUS. A password can be rotated between that resolve and
// this connect, or the database can lag the backend by the grace period the
// rotation allows; either way the other version is the one that works. Only
// an authentication failure triggers the retry — a refused connection or a
// bad host is not a rotation, and retrying with an older password would
// only hide it.
func openSQL(drv, dsn string) (*sql.DB, error) {
	db, err := openDriver(drv, dsn)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if err := db.PingContext(ctx); err != nil {
		prev := previousDSN(dsn)
		if prev == "" || prev == dsn || !isAuthError(err) {
			db.Close()
			return nil, err
		}
		db.Close()
		fmt.Fprintf(os.Stderr, "artio-extract: authentication failed with the current credential (%v); retrying with the previous version\n", redactErr(err))
		db, err = openDriver(drv, prev)
		if err != nil {
			return nil, err
		}
		if err := db.PingContext(ctx); err != nil {
			db.Close()
			return nil, fmt.Errorf("both the current and the previous credential were refused: %w", err)
		}
	}
	return db, nil
}

// previousDSN derives the fallback DSN. When the DSN came straight from
// PARQ_DSN the previous one is PARQ_DSN_PREVIOUS; when the flag embedded
// ${PARQ_DSN} in a longer string the same substitution is made. Both are read
// through secretenv, as resolveDSN read them before the first connect; an
// error there was reported then, so one here means no fallback.
func previousDSN(dsn string) string {
	prev, err := secretenv.Get(DSNPreviousEnv)
	if err != nil || prev == "" {
		return ""
	}
	if cur, err := secretenv.Get(DSNEnv); err == nil && cur != "" && strings.Contains(dsn, cur) {
		return strings.Replace(dsn, cur, prev, 1)
	}
	return prev
}

// isAuthError recognises the drivers' ways of saying the credential was
// refused. Anything else is not a rotation.
func isAuthError(err error) bool {
	msg := strings.ToLower(err.Error())
	for _, m := range []string{
		"password authentication failed", "28p01", "sqlstate 28", "28000", // postgres
		"access denied for user",              // mysql, mariadb
		"login failed for user",               // sql server, sybase
		"ora-01017",                           // oracle
		"invalid authorization specification", // db2 / odbc
		"authentication failed", "invalid username", "invalid password",
	} {
		if strings.Contains(msg, m) {
			return true
		}
	}
	return false
}

// redactErr strips anything that looks like a password from a driver
// error before it reaches stderr.
func redactErr(err error) string {
	msg := err.Error()
	if i := strings.Index(msg, "://"); i >= 0 {
		if at := strings.Index(msg[i:], "@"); at >= 0 {
			if colon := strings.Index(msg[i+3:i+at], ":"); colon >= 0 {
				msg = msg[:i+3+colon+1] + "***" + msg[i+at:]
			}
		}
	}
	return msg
}

// boundLiteral renders a watermark bound as a literal the engine will
// compare correctly.
//
// MAX() comes back through database/sql as text, and for a timestamp that
// text is Go's own rendering — "2026-08-24 00:00:00 +0000 UTC" — which no
// database parses. A bound that parses as a time is therefore re-rendered:
// Oracle gets the ANSI TIMESTAMP literal, which is independent of the
// session's NLS format (a plain string there raised ORA-01843 on the first
// watermarked run); everything else gets the ISO form every engine reads.
// A bound that is not a time is quoted as it was.
// validIdentifier accepts a column name and refuses anything that is not one.
//
// A watermark column arrives from the destination table's properties, the same
// place the watermark value does, and unlike the value it cannot be quoted on
// the way in: Postgres wants "col", MySQL wants `col`, and a name that is
// already quoted differently would then be wrong. So the check is on the shape.
//
// What a column name is here: letters, digits and underscores, optionally
// qualified with a dot, not starting with a digit. Real columns fit; `1=1) OR
// (1=1` does not.
func validIdentifier(name string) error {
	if name == "" {
		return fmt.Errorf("WATERMARK_COLUMN_MISSING: no watermark column to bound the read by")
	}
	for i, part := range strings.Split(name, ".") {
		if part == "" {
			return fmt.Errorf(
				"WATERMARK_COLUMN_NOT_AN_IDENTIFIER: %q has an empty part; a column name is "+
					"letters, digits and underscores, optionally qualified with a dot", name)
		}
		for j, r := range part {
			letter := r == '_' || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z')
			digit := r >= '0' && r <= '9'
			switch {
			case letter || (digit && j > 0):
				continue
			case digit:
				// Legal later, not first: saying "contains a digit" would be
				// wrong and would send someone looking at the wrong character.
				return fmt.Errorf(
					"WATERMARK_COLUMN_NOT_AN_IDENTIFIER: %q starts with a digit, which a column "+
						"name cannot. It is placed into the query as an identifier, so a value "+
						"that is not one would change the query. It came from the destination "+
						"table's properties; check what wrote it there", name)
			default:
				return fmt.Errorf(
					"WATERMARK_COLUMN_NOT_AN_IDENTIFIER: %q contains %q, which a column name "+
						"cannot. It is placed into the query as an identifier, so a value that "+
						"is not one would change the query. It came from the destination "+
						"table's properties; check what wrote it there",
					name, string(r))
			}
		}
		_ = i
	}

	return nil
}

// boundLiteral renders a watermark as a SQL literal, or refuses.
//
// The value is inlined into the extraction's WHERE clause, and it does not come
// from the operator: the runner reads it from the destination table's Iceberg
// properties. So write access to the destination decides what text reaches the
// *source* database — a boundary worth stating, because it runs the opposite
// way to the one people expect.
//
// Doubling quotes is not enough on its own. MySQL and MariaDB treat backslash
// as an escape inside a string literal unless NO_BACKSLASH_ESCAPES is set, and
// it is not by default, so a value of
//
//	x\' OR 1=1 --
//
// escaped by doubling becomes 'x\” OR 1=1 -- ' — where \' is a literal
// apostrophe, the next quote closes the string, and the rest is SQL.
//
// Rather than escape per dialect, a watermark is checked for being a watermark.
// It is a bound on an ordered column: a timestamp, a number, or a short opaque
// token. None of those contains a quote or a backslash, and a value that does
// is not a watermark whatever else it is. Refusing is also the answer that does
// not depend on which database is at the other end, which matters for a tool
// that speaks to six.
func boundLiteral(drv, v string) (string, error) {
	if lit, ok := timestampLiteral(drv, v); ok {
		// Reformatted from a parsed time, so nothing of the input survives
		// into the query except the instant it denoted.
		return lit, nil
	}
	return quotedLiteral(v)
}

// columnBound is the bound for a column the database returns as text, which
// is compared as text and so keeps its own form (see sqlextract.MaxValue);
// for any other column, boundLiteral.
func columnBound(drv, v string, text bool) (string, error) {
	if text {
		return quotedLiteral(v)
	}
	return boundLiteral(drv, v)
}

// quotedLiteral is v as a string literal, refused when it could change the
// query it is placed in.
func quotedLiteral(v string) (string, error) {
	// A quote is allowed and doubled, which every engine understands and which
	// keeps a legitimate value like O'Neil working. A backslash is not: it is
	// the character that makes doubling insufficient, and no watermark needs
	// one.
	if bad := strings.IndexByte(v, '\\'); bad >= 0 {
		return "", fmt.Errorf(
			"WATERMARK_NOT_A_VALUE: the watermark %q contains a backslash at %d. Doubling quotes "+
				"does not neutralise it on MySQL or MariaDB, where a backslash escapes inside a "+
				"string literal, so this value could change the query it is placed in. A "+
				"watermark is a bound on an ordered column and does not need one. It came from "+
				"the destination table's properties; check what wrote it there",
			v, bad)
	}
	for _, r := range v {
		if r < 0x20 || r == 0x7f {
			return "", fmt.Errorf(
				"WATERMARK_NOT_A_VALUE: the watermark %q contains a control character", v)
		}
	}

	return "'" + sqlEscape(v) + "'", nil
}

// timestampLiteral recognises the timestamp shapes a watermark arrives in.
func timestampLiteral(drv, v string) (string, bool) {
	for _, layout := range []string{
		"2006-01-02 15:04:05.999999999 -0700 MST",
		"2006-01-02 15:04:05.999999999 -0700 -0700",
		time.RFC3339Nano,
		"2006-01-02 15:04:05.999999999",
		"2006-01-02T15:04:05.999999999",
		"2006-01-02",
	} {
		t, err := time.Parse(layout, v)
		if err != nil {
			continue
		}
		iso := t.Format("2006-01-02 15:04:05.999999")
		if drv == "oracle" {
			return "TIMESTAMP '" + iso + "'", true
		}
		return "'" + iso + "'", true
	}

	return "", false
}
