// Command memv2 is the out-of-process connector the contract v2 tests run:
// artio-connect's reference v2 connector (connectv2/memory) over a fixed
// table, served by process.Serve, which offers protocol 2 for it and
// protocol 1 to a platform that asks for that.
package main

import (
	"fmt"
	"time"

	"github.com/xogtatech/artio-connect/connectv2"
	"github.com/xogtatech/artio-connect/connectv2/memory"
	"github.com/xogtatech/artio-connect/process"
)

func main() {
	connectv2.Register(memory.New("memv2", map[string]memory.Table{"T": Table(500)}))
	process.Serve()
}

// Table is n rows of every kind the extract lands: a key, a nullable name, a
// card number in digits, a scaled decimal, a date, an instant with an
// offset, and an increasing, never-null version for a watermark. The same
// function is in the test (v2table_test.go); keep them alike.
func Table(n int) memory.Table {
	s := connectv2.Schema{Columns: []connectv2.Column{
		{Name: "ID", Type: connectv2.Type{Kind: connectv2.KindInt64}, NotNull: true},
		{Name: "NAME", Type: connectv2.Type{Kind: connectv2.KindString}},
		{Name: "CARD", Type: connectv2.Type{Kind: connectv2.KindString}},
		{Name: "AMOUNT", Type: connectv2.Decimal(12, 2)},
		{Name: "BORN", Type: connectv2.Type{Kind: connectv2.KindDate}},
		{Name: "SEEN", Type: connectv2.Type{Kind: connectv2.KindTimestampTZ}},
		{Name: "VERSION", Type: connectv2.Type{Kind: connectv2.KindInt64}, NotNull: true},
	}}
	t := memory.Table{Schema: s}
	base := time.Date(2026, 1, 2, 3, 4, 5, 0, time.FixedZone("", 3600))
	for i := 0; i < n; i++ {
		name := connectv2.StringValue(fmt.Sprintf("PERSON-%03d", i))
		if i%7 == 3 {
			name = connectv2.Value{}
		}
		t.Rows = append(t.Rows, []connectv2.Value{
			connectv2.Int64Value(int64(i + 1)),
			name,
			connectv2.StringValue(fmt.Sprintf("4%015d", 1000003*i)),
			connectv2.DecimalValue(fmt.Sprintf("%d.%02d", i*13-400, i%100)),
			connectv2.DateValue(1950+i%60, time.Month(1+i%12), 1+i%28),
			connectv2.TimestampTZValue(base.Add(time.Duration(i) * 90 * time.Minute)),
			connectv2.Int64Value(int64(1000 + 2*i)),
		})
	}
	return t
}
