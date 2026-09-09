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
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/XogtaTech/snook-extract/internal/manifest"
	"github.com/XogtaTech/snook-extract/internal/pipeline"
	"github.com/XogtaTech/snook-extract/internal/sqlextract"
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
	driver := fs.String("driver", "", "postgres | mysql | sqlserver | oracle | db2")
	dsn := fs.String("dsn", "", "connection string; ${ENV_VARS} are expanded, so keep passwords in the environment")
	query := fs.String("query", "", "extraction SQL (source-side predicates welcome)")
	tableFlag := fs.String("from-table", "", "shorthand: SELECT * FROM <table>")
	out := fs.String("out", "", "output Parquet path (a directory when -parallel > 1)")
	label := fs.String("table", "", "table label for the manifest")
	description := fs.String("description", "", "what this pipeline is for; carried into the manifest for lineage")
	prev := fs.String("prev-manifest", "", "previous manifest (hash chain)")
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
	// rather than in a file beside the last run — see snook-load's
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
	_ = fs.Parse(args)

	if *schemaOnly || *sampleRows > 0 || *listTables {
		if *driver == "" || *dsn == "" {
			fmt.Fprintln(os.Stderr, "sql -schema-only/-sample/-list-tables requires -driver and -dsn")
			return 2
		}
	} else if *driver == "" || *dsn == "" || *out == "" {
		fmt.Fprintln(os.Stderr, "sql requires -driver, -dsn and -out")
		return 2
	}
	if !*listTables && (*query == "") == (*tableFlag == "") {
		fmt.Fprintln(os.Stderr, "sql requires exactly one of -query or -from-table")
		return 2
	}
	if strings.EqualFold(*driver, "teradata") {
		fmt.Fprintln(os.Stderr, `no viable pure-Go Teradata driver exists (the vendor's GoSQL
driver is an unsupported Go plugin locked to Go 1.14.6). Options:
  - online:  -driver odbc with the Teradata ODBC driver (build with -tags odbcsql)
  - bulk:    FastExport/TPT export files decoded via the snook-decode path (roadmap)`)
		return 2
	}
	drv, ok := driverMap[strings.ToLower(*driver)]
	if !ok {
		fmt.Fprintf(os.Stderr, "unknown driver %q (supported: postgres, mysql, sqlserver, oracle, db2, sybase, odbc)\n", *driver)
		return 2
	}
	if drv == "odbc" && !odbcAvailable {
		fmt.Fprintln(os.Stderr, "this binary was built without ODBC support; rebuild with: go build -tags odbcsql ./cmd/snook-extract (requires unixODBC/system ODBC + the engine's ODBC driver; see docs/native-drivers.md)")
		return 2
	}
	if drv == "go_ibm_db" && !db2Available {
		fmt.Fprintln(os.Stderr, "this binary was built without DB2 support; rebuild with: go build -tags db2sql ./cmd/snook-extract (requires IBM's CLI driver; see docs/native-drivers.md)")
		return 2
	}
	if *listTables {
		return sqlListTables(drv, os.ExpandEnv(*dsn))
	}
	if *schemaOnly {
		return sqlSchemaOnly(drv, os.ExpandEnv(*dsn), *query, *tableFlag)
	}
	if *sampleRows > 0 {
		return sqlSample(drv, os.ExpandEnv(*dsn), *query, *tableFlag, *sampleRows)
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

	db, err := openSQL(drv, os.ExpandEnv(*dsn))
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
		v, valid, err := sqlextract.MaxValue(db, q, effCol)
		if err != nil {
			fmt.Fprintf(os.Stderr, "watermark max: %v\n", err)
			return 1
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
			conds = append(conds, fmt.Sprintf("%s > %s", effCol, boundLiteral(drv, lower)))
		}
		if haveUpper {
			conds = append(conds, fmt.Sprintf("%s <= %s", effCol, boundLiteral(drv, upper)))
		}
		effQ = fmt.Sprintf("SELECT * FROM (%s) snook_extract_w WHERE %s", q, strings.Join(conds, " AND "))
	}

	// Built before a single row is read: a contract that declares protection
	// this run cannot apply must fail before it touches the source, not after
	// it has written a file somebody has to remember to delete.
	stage, err := buildStage(*tokSpec, *label, *tokWorkers, *vaultConc, *keyringConc, *vaultWindow)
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
	m.Source.DSN = sanitizeDSN(*dsn) // pre-expansion form, secrets masked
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
		if err := m.Finalize(*manifestPath, *prev); err != nil {
			fmt.Fprintf(os.Stderr, "write manifest: %v\n", err)
			return 1
		}
		fmt.Printf("snook-extract: %d rows -> %s (%d bytes)\nmanifest: %s\n", rows, *out, sumBytes, *manifestPath)
		if dqFailed {
			fmt.Fprintln(os.Stderr, "snook-extract: data quality rules failed; nothing was handed on")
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
func sanitizeDSN(dsn string) string {
	out := dsnKVSingle.ReplaceAllString(dsn, "$1=***")
	out = dsnKVDouble.ReplaceAllString(out, "$1=***")
	out = dsnKV.ReplaceAllString(out, "$1=***")
	return maskUserInfo(out)
}

// maskUserInfo masks the password in the two userinfo shapes:
//
//	scheme://user:password@host/db
//	user:password@tcp(host:3306)/db      (the native MySQL form, no scheme)
//
// It finds the last at-sign before the path rather than the first, which a
// regular expression of the obvious kind does not.
//
// An at-sign is a legal password character, and both parsers this has to agree
// with say so: Go's MySQL driver looks for the last '@' before the last '/',
// and net/url takes the last '@' in the authority. Stopping at the first one
// left everything after it in the manifest — "audit:synthetic@TAIL_SECRET@tcp(…)"
// masked as "audit:***@TAIL_SECRET@tcp(…)", which is a password with its head
// cut off and its tail published.
//
// Where the boundaries cannot be found the whole string is masked. A DSN this
// cannot parse is a DSN whose password this cannot locate, and a record is
// worth less than a credential.
func maskUserInfo(dsn string) string {
	authority, prefix, suffix := userInfoSpan(dsn)
	if authority == "" {
		return dsn
	}
	at := strings.LastIndex(authority, "@")
	if at < 0 {
		return dsn // no credentials in it
	}
	userinfo := authority[:at]
	colon := strings.Index(userinfo, ":")
	if colon < 0 {
		return dsn // a user and no password
	}

	return prefix + userinfo[:colon] + ":***" + authority[at:] + suffix
}

// userInfoSpan returns the part of the DSN that may carry credentials, and
// what surrounds it.
func userInfoSpan(dsn string) (authority, prefix, suffix string) {
	if i := strings.Index(dsn, "://"); i >= 0 {
		rest := dsn[i+3:]
		end := strings.IndexAny(rest, "/?#")
		if end < 0 {
			end = len(rest)
		}

		return rest[:end], dsn[:i+3], rest[end:]
	}
	// The driver form: everything up to the last "/" may hold the credentials,
	// because the database name follows it. Without one, the whole string.
	if i := strings.LastIndex(dsn, "/"); i >= 0 {
		return dsn[:i], "", dsn[i:]
	}

	return dsn, "", ""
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

// openSQL opens and pings, falling back to the previous credential across
// a rotation.
//
// snook-run resolves the contract's dsn_ref and, when the secrets backend
// still holds the version before the last rotation, hands it over in
// PARQ_DSN_PREVIOUS. A password can be rotated between that resolve and
// this connect, or the database can lag the backend by the grace period the
// rotation allows; either way the other version is the one that works. Only
// an authentication failure triggers the retry — a refused connection or a
// bad host is not a rotation, and retrying with an older password would
// only hide it.
func openSQL(drv, dsn string) (*sql.DB, error) {
	db, err := sql.Open(drv, dsn)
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
		fmt.Fprintf(os.Stderr, "snook-extract: authentication failed with the current credential (%v); retrying with the previous version\n", redactErr(err))
		db, err = sql.Open(drv, prev)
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
// ${PARQ_DSN} in a longer string the same substitution is made.
func previousDSN(dsn string) string {
	prev := os.Getenv("PARQ_DSN_PREVIOUS")
	if prev == "" {
		return ""
	}
	if cur := os.Getenv("PARQ_DSN"); cur != "" && strings.Contains(dsn, cur) {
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
func boundLiteral(drv, v string) string {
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
			return "TIMESTAMP '" + iso + "'"
		}
		return "'" + iso + "'"
	}
	return "'" + sqlEscape(v) + "'"
}
