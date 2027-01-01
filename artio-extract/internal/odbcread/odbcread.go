//go:build odbcsql

// Package odbcread reads query results over ODBC for artio-extract.
//
// It is a database/sql driver of its own over the bindings of
// github.com/alexbrainman/odbc, whose driver cannot carry an extract: it
// reads DECIMAL and NUMERIC as float64, which rounds money past 15 digits
// without a word; it reports no column types, so every column landed as text
// under an empty type; and it builds dates and times in the extracting host's
// zone, which moves the ones that fall in that zone's daylight-saving gap.
//
// Here a decimal, a time and any type this package does not know is the text
// the ODBC driver gives for it; a date and a timestamp are the fields it gives,
// written out with no zone, because ODBC names none. Only reading is
// supported, with no query parameters.
package odbcread

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"
	"io"
	"math"
	"strings"
	"sync"
	"unicode/utf16"
	"unsafe"

	"github.com/alexbrainman/odbc"
	"github.com/alexbrainman/odbc/api"
)

// Open returns a pool over an ODBC connection string.
func Open(dsn string) *sql.DB { return sql.OpenDB(connector(dsn)) }

// environment is the process's one ODBC environment handle.
var environment = sync.OnceValues(func() (api.SQLHENV, error) {
	var none, out api.SQLHANDLE
	if ret := api.SQLAllocHandle(api.SQL_HANDLE_ENV, none, &out); odbc.IsError(ret) {
		return api.SQLHENV(out), errors.New("odbc: no environment handle")
	}
	env := api.SQLHENV(out)
	if ret := api.SQLSetEnvUIntPtrAttr(env, api.SQL_ATTR_ODBC_VERSION, api.SQL_OV_ODBC3, 0); odbc.IsError(ret) {
		return env, odbc.NewError("SQLSetEnvAttr", env)
	}
	return env, nil
})

type connector string

func (c connector) Driver() driver.Driver { return Driver{} }

func (c connector) Connect(context.Context) (driver.Conn, error) { return Driver{}.Open(string(c)) }

// Driver opens connections. sqlextract knows an ODBC connection by its type.
type Driver struct{}

func (Driver) Open(dsn string) (driver.Conn, error) {
	env, err := environment()
	if err != nil {
		return nil, err
	}
	var out api.SQLHANDLE
	if ret := api.SQLAllocHandle(api.SQL_HANDLE_DBC, api.SQLHANDLE(env), &out); odbc.IsError(ret) {
		return nil, odbc.NewError("SQLAllocHandle", env)
	}
	h := api.SQLHDBC(out)
	text := api.StringToUTF16(dsn)
	if ret := api.SQLDriverConnect(h, 0, (*api.SQLWCHAR)(unsafe.Pointer(&text[0])), api.SQL_NTS,
		nil, 0, nil, api.SQL_DRIVER_NOPROMPT); odbc.IsError(ret) {
		err := odbc.NewError("SQLDriverConnect", h)
		api.SQLFreeHandle(api.SQL_HANDLE_DBC, out)
		return nil, err
	}
	return &conn{h}, nil
}

type conn struct{ h api.SQLHDBC }

var errReadOnly = errors.New("odbc: only queries without parameters are supported")

func (c *conn) Prepare(string) (driver.Stmt, error) { return nil, errReadOnly }
func (c *conn) Begin() (driver.Tx, error)           { return nil, errReadOnly }

func (c *conn) Close() error {
	var err error
	if ret := api.SQLDisconnect(c.h); odbc.IsError(ret) {
		err = odbc.NewError("SQLDisconnect", c.h)
	}
	api.SQLFreeHandle(api.SQL_HANDLE_DBC, api.SQLHANDLE(c.h))
	return err
}

func (c *conn) QueryContext(ctx context.Context, query string, args []driver.NamedValue) (_ driver.Rows, err error) {
	if len(args) > 0 {
		return nil, errReadOnly
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	var out api.SQLHANDLE
	if ret := api.SQLAllocHandle(api.SQL_HANDLE_STMT, api.SQLHANDLE(c.h), &out); odbc.IsError(ret) {
		return nil, odbc.NewError("SQLAllocHandle", c.h)
	}
	r := &rows{h: api.SQLHSTMT(out), buf: make([]byte, 8192)}
	defer func() {
		if err != nil {
			_ = r.Close()
		}
	}()
	text := api.StringToUTF16(query)
	if ret := api.SQLPrepare(r.h, (*api.SQLWCHAR)(unsafe.Pointer(&text[0])), api.SQL_NTS); odbc.IsError(ret) {
		return nil, odbc.NewError("SQLPrepare", r.h)
	}
	if ret := api.SQLExecute(r.h); odbc.IsError(ret) && ret != api.SQL_NO_DATA {
		return nil, odbc.NewError("SQLExecute", r.h)
	}
	var n api.SQLSMALLINT
	if ret := api.SQLNumResultCols(r.h, &n); odbc.IsError(ret) {
		return nil, odbc.NewError("SQLNumResultCols", r.h)
	}
	if n < 1 {
		return nil, errors.New("odbc: the statement returns no columns")
	}
	for i := range int(n) {
		col, err := r.describe(i)
		if err != nil {
			return nil, err
		}
		r.cols = append(r.cols, col)
	}
	return r, nil
}

type column struct {
	name             string
	sqlType          api.SQLSMALLINT
	size             api.SQLULEN
	digits, nullable api.SQLSMALLINT
}

type rows struct {
	h    api.SQLHSTMT
	cols []column
	buf  []byte // one chunk of one value
}

func (r *rows) describe(i int) (column, error) {
	var c column
	name := make([]uint16, 256)
	for {
		var n api.SQLSMALLINT
		if ret := api.SQLDescribeCol(r.h, api.SQLUSMALLINT(i+1), (*api.SQLWCHAR)(unsafe.Pointer(&name[0])), // #nosec G115 -- i is below SQLNumResultCols, a SQLSMALLINT
			api.SQLSMALLINT(len(name)), &n, &c.sqlType, &c.size, &c.digits, &c.nullable); odbc.IsError(ret) { // #nosec G115 -- 256, or n+1 for an n below math.MaxInt16
			return c, odbc.NewError("SQLDescribeCol", r.h)
		}
		if int(n) < len(name) {
			c.name = string(utf16.Decode(name[:n]))
			return c, nil
		}
		if n == math.MaxInt16 {
			return c, errors.New("odbc: a column name too long to read")
		}
		name = make([]uint16, int(n)+1)
	}
}

func (r *rows) Columns() []string {
	names := make([]string, len(r.cols))
	for i, c := range r.cols {
		names[i] = c.name
	}
	return names
}

func (r *rows) Close() error {
	if ret := api.SQLFreeHandle(api.SQL_HANDLE_STMT, api.SQLHANDLE(r.h)); odbc.IsError(ret) {
		return fmt.Errorf("odbc: SQLFreeHandle returned %d", ret)
	}
	return nil
}

// typeNames are the names sqlextract knows an ODBC type by. The ones not here
// are read as text. A TINYINT is signed in some databases and not in others,
// and ODBC's description does not say which: SMALLINT holds both.
var typeNames = map[api.SQLSMALLINT]string{
	api.SQL_BIT:            "BIT",
	api.SQL_TINYINT:        "SMALLINT",
	api.SQL_SMALLINT:       "SMALLINT",
	api.SQL_INTEGER:        "INTEGER",
	api.SQL_BIGINT:         "BIGINT",
	api.SQL_REAL:           "REAL",
	api.SQL_FLOAT:          "DOUBLE",
	api.SQL_DOUBLE:         "DOUBLE",
	api.SQL_DECIMAL:        "DECIMAL",
	api.SQL_NUMERIC:        "NUMERIC",
	api.SQL_TYPE_DATE:      "DATE",
	api.SQL_TYPE_TIME:      "TIME",
	api.SQL_TYPE_TIMESTAMP: "TIMESTAMP",
	api.SQL_CHAR:           "CHAR",
	api.SQL_WCHAR:          "CHAR",
	api.SQL_VARCHAR:        "VARCHAR",
	api.SQL_WVARCHAR:       "VARCHAR",
	api.SQL_LONGVARCHAR:    "CLOB",
	api.SQL_WLONGVARCHAR:   "CLOB",
	api.SQL_BINARY:         "BINARY",
	api.SQL_VARBINARY:      "VARBINARY",
	api.SQL_GUID:           "UUID",
	api.SQL_LONGVARBINARY:  "BLOB",
}

func (r *rows) ColumnTypeDatabaseTypeName(i int) string {
	if n, ok := typeNames[r.cols[i].sqlType]; ok {
		return n
	}
	return fmt.Sprintf("ODBC_%d", r.cols[i].sqlType)
}

func (r *rows) ColumnTypeLength(i int) (int64, bool) {
	switch r.ColumnTypeDatabaseTypeName(i) {
	case "CHAR", "VARCHAR":
		return int64(r.cols[i].size), true // #nosec G115 -- a character column's declared length
	}
	return 0, false
}

func (r *rows) ColumnTypePrecisionScale(i int) (precision, scale int64, ok bool) {
	switch r.cols[i].sqlType {
	case api.SQL_DECIMAL, api.SQL_NUMERIC:
		return int64(r.cols[i].size), int64(r.cols[i].digits), true // #nosec G115 -- a decimal's precision, at most a few hundred
	}
	return 0, 0, false
}

func (r *rows) ColumnTypeNullable(i int) (nullable, ok bool) {
	const no, yes = 0, 1 // SQL_NO_NULLS, SQL_NULLABLE; 2 is unknown
	n := r.cols[i].nullable
	return n != no, n == no || n == yes
}

func (r *rows) Next(dest []driver.Value) error {
	ret := api.SQLFetch(r.h)
	if ret == api.SQL_NO_DATA {
		return io.EOF
	}
	if odbc.IsError(ret) {
		return odbc.NewError("SQLFetch", r.h)
	}
	for i, c := range r.cols {
		v, err := r.value(i, c)
		if err != nil {
			return fmt.Errorf("column %q: %w", c.name, err)
		}
		dest[i] = v
	}
	return nil
}

func (r *rows) value(i int, c column) (driver.Value, error) {
	switch c.sqlType {
	case api.SQL_BIT:
		var v uint8
		return fixed(r, i, api.SQL_C_BIT, &v, func() driver.Value { return v != 0 })
	case api.SQL_TINYINT, api.SQL_SMALLINT, api.SQL_INTEGER, api.SQL_BIGINT:
		// The widest: sqlextract refuses a value its column's type does not
		// hold, where a narrower read would leave that to the driver.
		var v int64
		return fixed(r, i, api.SQL_C_SBIGINT, &v, func() driver.Value { return v })
	case api.SQL_REAL, api.SQL_FLOAT, api.SQL_DOUBLE:
		var v float64
		return fixed(r, i, api.SQL_C_DOUBLE, &v, func() driver.Value { return v })
	case api.SQL_TYPE_DATE:
		var v api.SQL_DATE_STRUCT
		return fixed(r, i, api.SQL_TYPE_DATE, &v, func() driver.Value {
			return fmt.Sprintf("%04d-%02d-%02d", v.Year, v.Month, v.Day)
		})
	case api.SQL_TYPE_TIMESTAMP:
		var v api.SQL_TIMESTAMP_STRUCT
		return fixed(r, i, api.SQL_C_TYPE_TIMESTAMP, &v, func() driver.Value {
			t := fmt.Sprintf("%04d-%02d-%02d %02d:%02d:%02d.%09d", v.Year, v.Month, v.Day, v.Hour, v.Minute, v.Second, v.Fraction)
			return strings.TrimRight(strings.TrimRight(t, "0"), ".")
		})
	case api.SQL_BINARY, api.SQL_VARBINARY, api.SQL_LONGVARBINARY:
		b, null, err := r.data(i, api.SQL_C_BINARY, 0)
		if err != nil || null {
			return nil, err
		}
		return b, nil
	}
	// Everything else as UTF-16, so that no client character set is between
	// the database's text and the file's.
	b, null, err := r.data(i, api.SQL_C_WCHAR, 2)
	if err != nil || null {
		return nil, err
	}
	if len(b) == 0 {
		return "", nil
	}
	s := string(utf16.Decode(unsafe.Slice((*uint16)(unsafe.Pointer(&b[0])), len(b)/2)))
	switch c.sqlType {
	case api.SQL_DECIMAL, api.SQL_NUMERIC:
		s = strings.TrimSpace(s)
	case api.SQL_GUID:
		s = strings.ToLower(s) // drivers differ, and a join must not
	}
	return s, nil
}

// fixed reads column i into v, a value of the size its C type has.
func fixed[T any](r *rows, i int, ctype api.SQLSMALLINT, v *T, value func() driver.Value) (driver.Value, error) {
	var n api.SQLLEN
	ret := api.SQLGetData(r.h, api.SQLUSMALLINT(i+1), ctype, api.SQLPOINTER(unsafe.Pointer(v)), api.SQLLEN(unsafe.Sizeof(*v)), &n) // #nosec G115 -- i is below SQLNumResultCols, a SQLSMALLINT, and v is a few bytes
	if odbc.IsError(ret) {
		return nil, odbc.NewError("SQLGetData", r.h)
	}
	if n == api.SQL_NULL_DATA {
		return nil, nil
	}
	return value(), nil
}

// data reads the whole of column i, a chunk at a time. Each chunk but the last
// ends in a terminator of the given size, which is not data.
func (r *rows) data(i int, ctype api.SQLSMALLINT, terminator int) (out []byte, null bool, err error) {
	room := len(r.buf) - terminator
	out = []byte{}
	for {
		var n api.SQLLEN                                                                                                                // the length still to come, before this chunk
		ret := api.SQLGetData(r.h, api.SQLUSMALLINT(i+1), ctype, api.SQLPOINTER(unsafe.Pointer(&r.buf[0])), api.SQLLEN(len(r.buf)), &n) // #nosec G115 -- i is below SQLNumResultCols, a SQLSMALLINT
		switch {
		case ret == api.SQL_NO_DATA:
			return out, false, nil
		case odbc.IsError(ret):
			return nil, false, odbc.NewError("SQLGetData", r.h)
		case n == api.SQL_NULL_DATA:
			return nil, true, nil
		case n >= 0 && int(n) <= room:
			return append(out, r.buf[:n]...), false, nil
		}
		out = append(out, r.buf[:room]...)
	}
}
