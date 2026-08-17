package parquetw

import (
	"strconv"
	"strings"

	"github.com/apache/arrow-go/v18/arrow"
	"github.com/xogtatech/gomainframe/copybook"
)

// BuildSchema maps the children of the root record node to an Arrow schema.
// Type mapping:
//
//	alphanumeric (X/A)      -> UTF-8 string
//	numeric scale 0, <=9    -> int32
//	numeric scale 0, <=18   -> int64
//	numeric scale 0, >18    -> decimal128(digits, 0)
//	numeric scale > 0       -> decimal128(digits, scale)
//	COMP-1 / COMP-2         -> float32 / float64
//	group item              -> struct
//	OCCURS n                -> list<element>
func BuildSchema(root *copybook.Node, strictDecimal, displayString bool) *arrow.Schema {
	fields := make([]arrow.Field, 0, len(root.Children))
	for _, c := range root.Children {
		if c.Drop {
			continue
		}
		fields = append(fields, fieldFor(c, strictDecimal, displayString))
	}
	return arrow.NewSchema(fields, nil)
}

// fieldIDKey is the Arrow field-metadata key that arrow-go turns into a
// Parquet field_id. Spelled out rather than imported because pqarrow keeps its
// copy unexported.
const fieldIDKey = "PARQUET:field_id"

// AssignFieldIDs stamps Iceberg field IDs onto a written schema, numbering from
// 1 in written order and descending into structs and lists.
//
// Why this exists. A Parquet file written without field IDs can only be read
// through an Iceberg table by falling back to matching columns by name, which
// the table advertises as schema.name-mapping.default. That fallback is the
// corner of the spec engines skip: PyIceberg tracked it as a gap, iceberg-rust
// could not read such files at all until recently, and Databricks' own
// Iceberg-to-Delta converter refuses a table that carries the property outright
// — "Cannot convert Iceberg tables with column name mapping". Writing the IDs
// into the file removes the dependency rather than betting on it.
//
// The numbering assumes the destination table's schema is the one this file
// describes, which holds when the table is created from it. Committing a file
// whose IDs disagree with an existing table's would map columns to the wrong
// data, so the caller must verify rather than assume — see snook-load, which
// refuses a commit when the two disagree.
func AssignFieldIDs(fields []arrow.Field) []arrow.Field {
	next := 1
	return assignIDs(fields, &next)
}

func assignIDs(fields []arrow.Field, next *int) []arrow.Field {
	out := make([]arrow.Field, len(fields))
	for i, f := range fields {
		f.Metadata = withFieldID(f.Metadata, *next)
		*next++
		f.Type = assignIDsIn(f.Type, next)
		out[i] = f
	}
	return out
}

// assignIDsIn descends into the types that carry fields of their own. A list's
// element and a struct's members are schema fields in Iceberg and need IDs the
// same way the top level does.
func assignIDsIn(dt arrow.DataType, next *int) arrow.DataType {
	switch t := dt.(type) {
	case *arrow.StructType:
		return arrow.StructOf(assignIDs(t.Fields(), next)...)
	case *arrow.ListType:
		elem := t.ElemField()
		elem.Metadata = withFieldID(elem.Metadata, *next)
		*next++
		elem.Type = assignIDsIn(elem.Type, next)
		lt := arrow.ListOfField(elem)
		return lt
	default:
		return dt
	}
}

// withFieldID returns md with the field-id key set, replacing any existing one
// rather than appending a duplicate.
func withFieldID(md arrow.Metadata, id int) arrow.Metadata {
	keys := make([]string, 0, md.Len()+1)
	vals := make([]string, 0, md.Len()+1)
	for i := 0; i < md.Len(); i++ {
		if md.Keys()[i] == fieldIDKey {
			continue
		}
		keys = append(keys, md.Keys()[i])
		vals = append(vals, md.Values()[i])
	}
	keys = append(keys, fieldIDKey)
	vals = append(vals, strconv.Itoa(id))
	return arrow.NewMetadata(keys, vals)
}

func fieldFor(n *copybook.Node, strictDecimal, displayString bool) arrow.Field {
	dt := dataTypeFor(n, strictDecimal, displayString)
	if n.Occurs > 1 || n.DependingOn != "" {
		dt = arrow.ListOf(dt)
	}
	return arrow.Field{Name: Sanitize(n.Name), Type: dt, Nullable: true}
}

func dataTypeFor(n *copybook.Node, strictDecimal, displayString bool) arrow.DataType {
	if n.IsGroup() {
		children := make([]arrow.Field, 0, len(n.Children))
		for _, c := range n.Children {
			if c.Drop {
				continue
			}
			children = append(children, fieldFor(c, strictDecimal, displayString))
		}
		return arrow.StructOf(children...)
	}

	if n.Usage == copybook.DecFloat { // DECFLOAT decoded to a decimal string
		return arrow.BinaryTypes.String
	}

	if n.Pic == nil { // COMP-1 / COMP-2 without PICTURE
		if n.Usage == copybook.Comp1 {
			return arrow.PrimitiveTypes.Float32
		}
		return arrow.PrimitiveTypes.Float64
	}

	p := n.Pic
	if p.Category == copybook.CatAlnum || p.Category == copybook.CatDBCS || p.Category == copybook.CatEdited {
		return arrow.BinaryTypes.String
	}

	// display_pic_always_string: DISPLAY numerics kept as strings.
	if displayString && n.Usage == copybook.Display {
		return arrow.BinaryTypes.String
	}

	// effective integer width includes trailing-P scaling (value * 10^ScaleUp).
	effDigits := p.Digits + p.ScaleUp
	precision := int32(effDigits)
	if precision > 38 {
		precision = 38 // decimal128 ceiling; wider values are rare in COBOL
	}
	if p.Scale > 0 {
		return &arrow.Decimal128Type{Precision: precision, Scale: int32(p.Scale)}
	}
	if strictDecimal {
		return &arrow.Decimal128Type{Precision: precision, Scale: 0}
	}
	switch {
	case effDigits <= 9:
		return arrow.PrimitiveTypes.Int32
	case effDigits <= 18:
		return arrow.PrimitiveTypes.Int64
	default:
		return &arrow.Decimal128Type{Precision: precision, Scale: 0}
	}
}

// sanitize converts COBOL hyphenated names into snake_case, which downstream
// SQL engines (Spark, Databricks, Trino) handle without quoting.
// Sanitize is the COBOL-to-snake_case rule the Parquet writer applies to every
// column name. Exported so callers that need to match a column by the name it
// will be written under use this rule rather than a second copy of it.
func Sanitize(name string) string {
	return strings.ToLower(strings.ReplaceAll(name, "-", "_"))
}
