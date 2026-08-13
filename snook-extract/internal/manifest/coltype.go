package manifest

import (
	"fmt"

	"github.com/apache/arrow-go/v18/arrow"
)

// Column types, recorded rather than re-derived.
//
// The manifest's `type` is a SOURCE descriptor — `display:cat0:x10` says the
// copybook declared PIC X(10). It is deliberately source-level so the
// fingerprint changes when the source changes and not when a writer mapping
// choice does, and it must keep that shape.
//
// But it is the wrong answer to two other questions people actually ask. "What
// type is this column in the file?" and "what type is it in the table?" are not
// answered by the copybook's opinion, and `display:cat0:x10` shown in a column
// headed *destination* is simply false: the destination holds a string.
//
// So both are recorded here, derived from the Arrow schema the writer is about
// to use — the one artifact that is definitionally what gets written. Deriving
// them a second time from the descriptor string would be a second copy of a
// rule that already exists, which is how the manifest and the Parquet writer
// came to disagree about a column name once already.

// IcebergType maps an Arrow type to its Iceberg spelling.
//
// Iceberg's primitive set is narrower than Arrow's, and the places it is
// narrower are the places a wrong answer would be silently lossy — so an
// unmapped type returns "" and the caller reports it as unknown rather than
// guessing at something plausible.
func IcebergType(dt arrow.DataType) string {
	switch t := dt.(type) {
	case *arrow.StringType, *arrow.LargeStringType:
		return "string"
	case *arrow.BooleanType:
		return "boolean"
	case *arrow.Int8Type, *arrow.Int16Type, *arrow.Int32Type:
		return "int"
	case *arrow.Int64Type:
		return "long"
	case *arrow.Uint8Type, *arrow.Uint16Type, *arrow.Uint32Type:
		// Iceberg has no unsigned types; widening keeps every value
		// representable, which narrowing to the same width would not.
		return "long"
	case *arrow.Float32Type:
		return "float"
	case *arrow.Float64Type:
		return "double"
	case *arrow.Decimal128Type:
		return fmt.Sprintf("decimal(%d,%d)", t.Precision, t.Scale)
	case *arrow.Date32Type, *arrow.Date64Type:
		return "date"
	case *arrow.TimestampType:
		// Iceberg distinguishes zoned from unzoned, and the distinction is
		// carried in the Arrow type, so it survives the trip.
		if t.TimeZone != "" {
			return "timestamptz"
		}
		return "timestamp"
	case *arrow.Time32Type, *arrow.Time64Type:
		return "time"
	case *arrow.BinaryType, *arrow.LargeBinaryType:
		return "binary"
	case *arrow.FixedSizeBinaryType:
		return fmt.Sprintf("fixed[%d]", t.ByteWidth)
	case *arrow.ListType:
		if inner := IcebergType(t.Elem()); inner != "" {
			return "list<" + inner + ">"
		}
		return ""
	case *arrow.StructType:
		return "struct"
	}
	return ""
}

// PhysicalType renders the Arrow type as written to Parquet.
func PhysicalType(dt arrow.DataType) string {
	if dt == nil {
		return ""
	}
	return dt.String()
}

