// Package hana reads SAP HANA tables and queries through the published
// connector contract.
//
// Written against github.com/XogtaTech/artio-connect and nothing else from
// this platform, which is the point: if a connector for a real, awkward,
// commercially important source needs something the contract does not offer,
// the contract is not finished. What it needed is written up in FINDINGS.md.
//
// The driver is SAP's own github.com/SAP/go-hdb — pure Go, Apache-2.0,
// speaking the HANA SQL Command Network Protocol directly. No cgo and no
// proprietary SAP client, which is what makes an Apache-2.0 connector for a
// proprietary database possible at all.
package hana

import (
	"context"
	"database/sql"
	sqldriver "database/sql/driver"
	"errors"
	"fmt"
	"math/big"
	"net"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"

	connect "github.com/XogtaTech/artio-connect"

	_ "github.com/SAP/go-hdb/driver"
)

func init() {
	connect.Register(connect.Registration{
		Kind:     "hana",
		Contract: connect.Version,
		Describe: "SAP HANA table or query, over the native protocol",
		Open:     Open,
		Tables:   Tables,
		Keys:     Keys,
	})
}

// driverName is what database/sql is asked for. It is a variable so the
// connector's own test can point it at a scripted driver and run the whole
// conformance suite without a HANA instance — the alternative being a
// connector whose contract compliance is only ever checked by hand against a
// server nobody else has.
var driverName = "hdb"

// identifier is what may be interpolated into SQL as a name.
//
// Location becomes part of a SELECT, and a table name is not a bind
// parameter — there is no placeholder for an identifier in any SQL dialect,
// so it is either validated or it is an injection. HANA identifiers are
// letters, digits, underscore and #, $ and are optionally schema-qualified;
// anything else is refused here rather than quoted and hoped for.
var identifier = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_#$]*(\.[A-Za-z_][A-Za-z0-9_#$]*)?$`)

// Open connects, runs the query, and prepares to stream the result.
//
// Config:
//
//	Location            table, optionally SCHEMA.TABLE. Ignored when
//	                    Options["query"] is set.
//	Options["host"]     host:port of the HANA index server, required.
//	Options["user"]     database user, required.
//	Options["query"]    a SELECT to run instead of reading a table whole.
//	Options["schema"]   default schema for an unqualified query.
//	Options["tls"]      "off" for TLS without verifying the server's
//	                    certificate; anything else, including unset, means
//	                    TLS with the certificate verified.
//	Options["tls_server_name"]  when the certificate names something other
//	                    than the host that was dialled.
//	Options["fetch_size"]  rows per round trip; go-hdb's default otherwise.
//	Credential          the password.
func Open(ctx context.Context, cfg connect.Config) (connect.Source, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	host := strings.TrimSpace(cfg.Options["host"])
	if host == "" {
		return nil, errors.New("hana: options.host is required, as host:port of the index server")
	}
	user := strings.TrimSpace(cfg.Options["user"])
	if user == "" {
		return nil, errors.New("hana: options.user is required")
	}
	query, err := statement(cfg)
	if err != nil {
		return nil, err
	}
	db, password, err := connectDB(cfg, host, user)
	if err != nil {
		return nil, err
	}

	rows, err := db.QueryContext(ctx, query)
	if err != nil {
		db.Close()
		return nil, fmt.Errorf("hana: %s: %w", describeTarget(cfg), scrub(err, password))
	}
	cols, err := rows.Columns()
	if err != nil {
		rows.Close()
		db.Close()
		return nil, fmt.Errorf("hana: reading the result shape: %w", scrub(err, password))
	}
	if len(cols) == 0 {
		rows.Close()
		db.Close()
		return nil, fmt.Errorf("hana: %s returned no columns", describeTarget(cfg))
	}

	// Column types are asked for once and used to format dates and times
	// the way HANA means them. They are not always available — a driver may
	// decline — so every use of this is guarded.
	kinds := make([]string, len(cols))
	scales := make([]int, len(cols))
	for i := range scales {
		scales[i] = -1
	}
	if types, err := rows.ColumnTypes(); err == nil && len(types) == len(cols) {
		for i, t := range types {
			kinds[i] = strings.ToUpper(t.DatabaseTypeName())
			// The scale belongs to the column, not to the value.
			//
			// go-hdb returns DECIMAL as *big.Rat, which normalises: the
			// value 1234.50 from a DECIMAL(10,2) arrives as 12345/10 and
			// there is nothing left in it to say the column had two places.
			// Rendering from the value alone drops the trailing zero and
			// turns a declared cent into a tenth.
			if _, scale, ok := t.DecimalSize(); ok && scale >= 0 && scale <= 38 {
				scales[i] = int(scale)
			}
		}
	}

	s := &source{
		db: db, rows: rows, cols: cols, kinds: kinds, scales: scales,
		values:  make([]string, len(cols)),
		present: make([]bool, len(cols)),
		scan:    make([]any, len(cols)),
		holders: make([]any, len(cols)),
	}
	for i := range s.scan {
		s.scan[i] = &s.holders[i]
	}

	return s, nil
}

// connectDB resolves the password and opens one HANA session. The password
// is returned only so errors can be scrubbed of it.
func connectDB(cfg connect.Config, host, user string) (*sql.DB, string, error) {
	password := ""
	if cfg.Credential != nil {
		var err error
		password, err = cfg.Credential()
		if err != nil && !errors.Is(err, connect.ErrNoCredential) {
			// The platform's own message, not the driver's. Nothing from a
			// credential path is put in an error under any circumstances.
			return nil, "", fmt.Errorf("hana: resolving the password: %w", err)
		}
	}
	if password == "" {
		return nil, "", errors.New("hana: no password; the contract needs a credential " +
			"reference for this source (vault:, env: or file:)")
	}

	db, err := sql.Open(driverName, dsn(host, user, password, cfg.Options))
	if err != nil {
		// scrub, because a DSN carries the password and a driver that
		// echoes what it was given turns a config error into a disclosure
		// in whatever log this lands in.
		return nil, "", fmt.Errorf("hana: connecting to %s: %w", host, scrub(err, password))
	}
	// One connection. A source is read by one goroutine in order, and a pool
	// that opens five costs five HANA sessions per pipeline for no gain.
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)

	return db, password, nil
}

// discoveryDB is connectDB for the authoring calls, which need no table.
func discoveryDB(ctx context.Context, cfg connect.Config) (*sql.DB, string, error) {
	if err := ctx.Err(); err != nil {
		return nil, "", err
	}
	host := strings.TrimSpace(cfg.Options["host"])
	if host == "" {
		return nil, "", errors.New("hana: options.host is required, as host:port of the index server")
	}
	user := strings.TrimSpace(cfg.Options["user"])
	if user == "" {
		return nil, "", errors.New("hana: options.user is required")
	}

	return connectDB(cfg, host, user)
}

// systemSchema is a schema HANA keeps for itself: never a source of
// business data, and hundreds of tables a person would have to scroll past.
func systemSchema(name string) bool {
	return name == "SYS" || strings.HasPrefix(name, "_SYS") || strings.HasPrefix(name, "SAP_") ||
		name == "UIS" || name == "HANA_XS_BASE" || strings.HasPrefix(name, "XSSQLCC_")
}

// Tables lists the tables and views a person could onboard: those of
// options.schema when it is set, otherwise of every schema but HANA's own.
func Tables(ctx context.Context, cfg connect.Config) ([]connect.Table, error) {
	db, password, err := discoveryDB(ctx, cfg)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	schema := strings.TrimSpace(cfg.Options["schema"])
	var out []connect.Table
	for _, q := range []struct{ sql, kind string }{
		{"SELECT SCHEMA_NAME, TABLE_NAME FROM SYS.TABLES WHERE IS_SYSTEM_TABLE = 'FALSE' ORDER BY SCHEMA_NAME, TABLE_NAME", "table"},
		{"SELECT SCHEMA_NAME, VIEW_NAME FROM SYS.VIEWS ORDER BY SCHEMA_NAME, VIEW_NAME", "view"},
	} {
		rows, err := db.QueryContext(ctx, q.sql)
		if err != nil {
			return nil, fmt.Errorf("hana: listing %ss: %w", q.kind, scrub(err, password))
		}
		for rows.Next() {
			var sch, name string
			if err := rows.Scan(&sch, &name); err != nil {
				rows.Close()
				return nil, fmt.Errorf("hana: listing %ss: %w", q.kind, scrub(err, password))
			}
			if (schema != "" && sch != schema) || (schema == "" && systemSchema(sch)) {
				continue
			}
			out = append(out, connect.Table{Schema: sch, Name: name, Kind: q.kind})
		}
		err = rows.Err()
		rows.Close()
		if err != nil {
			return nil, fmt.Errorf("hana: listing %ss: %w", q.kind, scrub(err, password))
		}
	}

	return out, nil
}

// Keys reports each table's primary key, in key order, and its NOT NULL
// columns, for one schema.
func Keys(ctx context.Context, cfg connect.Config, schema string) ([]connect.TableKeys, error) {
	if !identifier.MatchString(schema) || strings.Contains(schema, ".") {
		return nil, fmt.Errorf("hana: %q is not a schema name", schema)
	}
	db, password, err := discoveryDB(ctx, cfg)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	byTable := map[string]*connect.TableKeys{}
	var order []string
	collect := func(q string, add func(k *connect.TableKeys, col string)) error {
		rows, err := db.QueryContext(ctx, q, schema)
		if err != nil {
			return fmt.Errorf("hana: reading keys of %s: %w", schema, scrub(err, password))
		}
		defer rows.Close()
		for rows.Next() {
			var table, col string
			if err := rows.Scan(&table, &col); err != nil {
				return fmt.Errorf("hana: reading keys of %s: %w", schema, scrub(err, password))
			}
			k, ok := byTable[table]
			if !ok {
				k = &connect.TableKeys{Schema: schema, Name: table}
				byTable[table] = k
				order = append(order, table)
			}
			add(k, col)
		}

		return rows.Err()
	}
	if err := collect("SELECT TABLE_NAME, COLUMN_NAME FROM SYS.CONSTRAINTS WHERE SCHEMA_NAME = ? AND IS_PRIMARY_KEY = 'TRUE' ORDER BY TABLE_NAME, POSITION",
		func(k *connect.TableKeys, col string) { k.PrimaryKey = append(k.PrimaryKey, col) }); err != nil {
		return nil, err
	}
	if err := collect("SELECT TABLE_NAME, COLUMN_NAME FROM SYS.TABLE_COLUMNS WHERE SCHEMA_NAME = ? AND IS_NULLABLE = 'FALSE' ORDER BY TABLE_NAME, POSITION",
		func(k *connect.TableKeys, col string) { k.NotNull = append(k.NotNull, col) }); err != nil {
		return nil, err
	}
	out := make([]connect.TableKeys, 0, len(order))
	for _, t := range order {
		out = append(out, *byTable[t])
	}

	return out, nil
}

// statement is the SQL that will actually run.
//
// A raw query is taken as given: whoever wrote the contract is trusted with
// SQL, and refusing to run one would make the connector useless for the
// delta reads that are most of what anybody wants from HANA. A table name is
// not trusted, because it is the field somebody fills in from a UI.
func statement(cfg connect.Config) (string, error) {
	if q := strings.TrimSpace(cfg.Options["query"]); q != "" {
		return q, nil
	}
	table := strings.TrimSpace(cfg.Location)
	if table == "" {
		return "", errors.New("hana: give a table as the location, or options.query")
	}
	if !identifier.MatchString(table) {
		return "", fmt.Errorf("hana: %q is not a plain table name; use options.query "+
			"for anything that is not SCHEMA.TABLE", table)
	}

	return "SELECT * FROM " + table, nil
}

func describeTarget(cfg connect.Config) string {
	if q := strings.TrimSpace(cfg.Options["query"]); q != "" {
		return "running the query"
	}

	return "reading " + strings.TrimSpace(cfg.Location)
}

// dsn builds go-hdb's URL. The password is escaped rather than concatenated:
// HANA passwords routinely contain @ and /, and a naive join silently
// produces a DSN pointing at a different host.
func dsn(host, user, password string, opts map[string]string) string {
	u := url.URL{Scheme: "hdb", User: url.UserPassword(user, password), Host: host}
	q := url.Values{}
	if strings.EqualFold(strings.TrimSpace(opts["tls"]), "off") {
		q.Set("TLSInsecureSkipVerify", "true")
	}
	// go-hdb speaks TLS only when a TLS parameter is present, so an unset
	// tls, documented as keeping TLS, connected in the clear and sent the
	// password with it. The server name turns it on, verified against the
	// host dialled unless tls_server_name says otherwise.
	name := strings.TrimSpace(opts["tls_server_name"])
	if name == "" {
		if h, _, err := net.SplitHostPort(host); err == nil {
			name = h
		} else {
			name = host
		}
	}
	q.Set("TLSServerName", name)
	if s := strings.TrimSpace(opts["schema"]); s != "" {
		q.Set("defaultSchema", s)
	}
	if f := strings.TrimSpace(opts["fetch_size"]); f != "" {
		if n, err := strconv.Atoi(f); err == nil && n > 0 {
			q.Set("fetchSize", strconv.Itoa(n))
		}
	}
	u.RawQuery = q.Encode()

	return u.String()
}

// scrub removes the password from anything on its way to a caller.
//
// Drivers differ on whether they echo the DSN in an error and there is no
// way to know from here, so the check is unconditional. An empty password is
// not searched for, because strings.ReplaceAll with an empty old string
// inserts the replacement between every character.
func scrub(err error, password string) error {
	if err == nil || password == "" {
		return err
	}
	msg := err.Error()
	cleaned := strings.ReplaceAll(msg, password, "[redacted]")
	cleaned = strings.ReplaceAll(cleaned, url.QueryEscape(password), "[redacted]")
	if cleaned == msg {
		return err
	}

	return errors.New(cleaned)
}

type source struct {
	db      *sql.DB
	rows    *sql.Rows
	cols    []string
	kinds   []string
	scales  []int
	values  []string
	present []bool
	scan    []any
	holders []any
	done    bool
	closed  bool
}

func (s *source) Columns() []string { return s.cols }

func (s *source) Next() ([]string, []bool, error) {
	// Sticky EOF. The platform's retry paths call Next again after an error,
	// and a source that restarts there silently doubles a load.
	if s.done {
		return nil, nil, connect.EOF
	}
	if !s.rows.Next() {
		s.done = true
		if err := s.rows.Err(); err != nil {
			return nil, nil, fmt.Errorf("hana: reading rows: %w", err)
		}

		return nil, nil, connect.EOF
	}
	for i := range s.holders {
		s.holders[i] = nil
	}
	if err := s.rows.Scan(s.scan...); err != nil {
		s.done = true

		return nil, nil, fmt.Errorf("hana: scanning a row: %w", err)
	}
	for i, v := range s.holders {
		// SQL NULL becomes absent, not empty.
		//
		// The present slice was invented for JSONL, where a key can be
		// missing. It turns out to be exactly what a relational NULL needs:
		// the contract says an absent field becomes a NULL downstream and an
		// empty one becomes an empty string, and that is precisely the
		// distinction HANA is making between NULL and ''. Collapsing them
		// would turn every NULL NVARCHAR into an empty string.
		if v == nil {
			s.values[i], s.present[i] = "", false

			continue
		}
		rendered, err := text(v, s.kindAt(i), s.scaleAt(i))
		if err != nil {
			s.done = true

			return nil, nil, fmt.Errorf("hana: column %s: %w", s.cols[i], err)
		}
		s.values[i], s.present[i] = rendered, true
	}

	return s.values, s.present, nil
}

func (s *source) kindAt(i int) string {
	if i < len(s.kinds) {
		return s.kinds[i]
	}

	return ""
}

// scaleAt is the column's declared decimal places, or -1 when the driver did
// not say.
func (s *source) scaleAt(i int) int {
	if i < len(s.scales) {
		return s.scales[i]
	}

	return -1
}

// text renders one value the way the contract wants it: as the string a
// person would recognise, with no locale and no inference.
//
// It returns an error rather than falling back to fmt.Sprint on a type it
// does not know. That fallback is what hid the bug this function was written
// with: go-hdb returns DECIMAL as its own driver.Decimal, which is
// `type Decimal big.Rat` — a named type, inheriting none of big.Rat's
// methods — and fmt.Sprint rendered it as "{{false [2469]} {false [2]}}".
// Every amount in an SAP system would have reached the warehouse as struct
// internals, looking like data. A wrong value is worse than an error here
// because nothing downstream can tell.
func text(v any, kind string, scale int) (string, error) {
	// driver.Valuer first, which is the standard library's own escape hatch
	// for a driver's private types and covers go-hdb's Decimal, NullDecimal,
	// NullLob and NullBytes in one rule rather than four. Bounded, because a
	// Valuer that returns itself would otherwise not terminate.
	for depth := 0; depth < 4; depth++ {
		valuer, ok := v.(sqldriver.Valuer)
		if !ok {
			break
		}
		inner, err := valuer.Value()
		if err != nil {
			return "", fmt.Errorf("converting a %T: %w", v, err)
		}
		if inner == nil {
			// A null wrapper — NullDecimal with Valid false, say. The caller
			// has already handled a bare nil; this is the wrapped form.
			return "", nil
		}
		v = inner
	}

	switch t := v.(type) {
	case string:
		return t, nil
	case []byte:
		// NVARCHAR and CLOB arrive as bytes from some drivers and as string
		// from others. Binary columns are hex, because a BLOB pasted raw
		// into a text pipeline is not recoverable.
		if isBinary(kind) {
			return fmt.Sprintf("%X", t), nil
		}

		return string(t), nil
	case time.Time:
		switch {
		case kind == "DATE" || kind == "DAYDATE":
			return t.Format("2006-01-02"), nil
		case kind == "TIME" || kind == "SECONDTIME":
			return t.Format("15:04:05"), nil
		default:
			// TIMESTAMP, SECONDDATE, LONGDATE. RFC 3339 with nanoseconds so
			// HANA's seven fractional digits survive the trip.
			return t.Format(time.RFC3339Nano), nil
		}
	case bool:
		return strconv.FormatBool(t), nil
	case int64:
		return strconv.FormatInt(t, 10), nil
	case float64:
		// -1 keeps the shortest representation that round-trips, rather
		// than padding a REAL out to seventeen digits.
		return strconv.FormatFloat(t, 'g', -1, 64), nil
	case *big.Rat:
		// The DECIMAL, once driver.Valuer has unwrapped it. Rendered at the
		// column's declared scale so an exact decimal does not become a
		// float on the way out — the one conversion that silently changes
		// money.
		return ratString(t, scale), nil
	case big.Rat:
		return ratString(&t, scale), nil
	case decimalDecomposer:
		// Built with Go 1.26 or later, go-hdb hands DECIMAL over as its own
		// decimal (database/sql's Decompose interface) rather than *big.Rat,
		// and every table with a money column failed on its first row.
		r, err := decomposedRat(t)
		if err != nil {
			return "", fmt.Errorf("a %s value: %w", kind, err)
		}
		return ratString(r, scale), nil
	case fmt.Stringer:
		return t.String(), nil
	default:
		return "", fmt.Errorf("no text form for a %T from a %s column; "+
			"this is a gap in the connector rather than in your data", v, kind)
	}
}

// ratString writes an exact rational as a plain decimal.
//
// The column's declared scale is used when the driver gave one, because the
// value cannot supply it: big.Rat normalises, so DECIMAL(10,2) holding
// 1234.50 arrives as 12345/10 and renders as "1234.5" — a declared cent
// shown as a tenth. Every row of that column then disagrees with the next
// about how many places it has, which is exactly what a fixed-scale type
// exists to prevent.
//
// Without a declared scale the denominator is used when it is a power of
// ten, and failing that enough digits to be exact.
func ratString(r *big.Rat, scale int) string {
	if scale >= 0 {
		return r.FloatString(scale)
	}
	if r.IsInt() {
		return r.Num().String()
	}
	den := r.Denom()
	derived := 0
	for d := new(big.Int).Set(den); d.Cmp(big.NewInt(1)) > 0; derived++ {
		q, m := new(big.Int).QuoRem(d, big.NewInt(10), new(big.Int))
		if m.Sign() != 0 {
			// Not a power of ten, so there is no exact short form. 34 is
			// HANA's maximum DECIMAL precision.
			return strings.TrimRight(strings.TrimRight(r.FloatString(34), "0"), ".")
		}
		d = q
	}

	return r.FloatString(derived)
}

// decimalDecomposer is database/sql's interface for a decimal value: its
// form, sign, coefficient (big-endian) and base-10 exponent.
type decimalDecomposer interface {
	Decompose(buf []byte) (form byte, negative bool, coefficient []byte, exponent int32)
}

func decomposedRat(d decimalDecomposer) (*big.Rat, error) {
	form, negative, coefficient, exponent := d.Decompose(nil)
	if form != 0 { // 1 infinite, 2 NaN: neither has a decimal text form
		return nil, fmt.Errorf("not a finite decimal (form %d)", form)
	}
	m := new(big.Int).SetBytes(coefficient)
	if negative {
		m.Neg(m)
	}
	ten := big.NewInt(10)
	if exponent >= 0 {
		return new(big.Rat).SetInt(m.Mul(m, new(big.Int).Exp(ten, big.NewInt(int64(exponent)), nil))), nil
	}
	return new(big.Rat).SetFrac(m, new(big.Int).Exp(ten, big.NewInt(int64(-exponent)), nil)), nil
}

func isBinary(kind string) bool {
	switch kind {
	case "BLOB", "VARBINARY", "BINARY", "BINTEXT", "ST_GEOMETRY", "ST_POINT":
		return true
	}

	return false
}

// Close releases the rows and the connection, and is safe twice and after
// EOF because the platform closes on the error path as well as the happy one.
func (s *source) Close() error {
	if s.closed {
		return nil
	}
	s.closed = true
	// The rows error is deliberately dropped: a closed result set that was
	// already drained reports the drain, and the caller has had that once.
	_ = s.rows.Close()

	return s.db.Close()
}
