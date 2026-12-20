package ingest

import (
	"testing"

	"github.com/apache/arrow-go/v18/arrow/array"
	"github.com/apache/arrow-go/v18/arrow/memory"
)

// artio-extract writes a TINYINT as INT32 annotated INT(8), which reads back
// as Arrow int8: it is an integer key like SMALLINT, not an unsupported type.
func TestATinyintColumnIsAnIntegerKey(t *testing.T) {
	b := array.NewInt8Builder(memory.DefaultAllocator)
	defer b.Release()
	b.AppendValues([]int8{-128, 0, 127}, nil)
	arr := b.NewArray()
	defer arr.Release()
	got, err := columnStringsFromArray(arr, arr.Len())
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 3 || got[0] != "-128" || got[1] != "0" || got[2] != "127" {
		t.Errorf("keys %v", got)
	}
}
