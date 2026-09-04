package ice

import (
	"fmt"
	"os"
	"sort"
	"strconv"
	"strings"

	"github.com/apache/arrow-go/v18/arrow/memory"
	"github.com/apache/arrow-go/v18/parquet/file"
	"github.com/apache/arrow-go/v18/parquet/pqarrow"
)

// CheckFileFieldIDs refuses a file whose Parquet field ids name different
// columns than the table's.
//
// A file may carry Iceberg field ids in its schema, and a reader that finds
// them trusts them over the table's name mapping: column with id 41 is the
// table's field 41, whatever the file calls it. That is right only when the
// ids came from this table. A writer that numbers columns by position gets
// the same answer as the table for the file the table was created from, and
// a different one the day the source gains a column in the middle: every
// column after it is read as its neighbour, and the new one is read as
// nothing — the day-4 card feed's AUTH-CHANNEL landed as ref_code_01 and no
// reader said a word. A file without ids is fine; the name mapping resolves
// it, and the loader keeps that mapping current.
func CheckFileFieldIDs(parquetPath string, fields []SchemaField) error {
	local, ok := localFile(parquetPath)
	if !ok {
		return nil
	}
	f, err := os.Open(local)
	if err != nil {
		return fmt.Errorf("open %s to read its field ids: %w", local, err)
	}
	defer f.Close()
	pf, err := file.NewParquetReader(f)
	if err != nil {
		return fmt.Errorf("read %s: %w", parquetPath, err)
	}
	defer pf.Close()
	reader, err := pqarrow.NewFileReader(pf, pqarrow.ArrowReadProperties{}, memory.DefaultAllocator)
	if err != nil {
		return fmt.Errorf("read %s: %w", parquetPath, err)
	}
	sch, err := reader.Schema()
	if err != nil {
		return fmt.Errorf("schema of %s: %w", parquetPath, err)
	}
	byID := map[int]string{}
	for _, tf := range fields {
		byID[tf.ID] = tf.Name
	}
	var wrong []string
	for _, af := range sch.Fields() {
		raw, has := af.Metadata.GetValue("PARQUET:field_id")
		if !has {
			continue
		}
		id, err := strconv.Atoi(raw)
		if err != nil || id < 0 {
			continue
		}
		name, known := byID[id]
		if !known {
			wrong = append(wrong, fmt.Sprintf("%s carries id %d, which is not on the table", af.Name, id))
			continue
		}
		if !strings.EqualFold(name, af.Name) {
			wrong = append(wrong, fmt.Sprintf("%s carries id %d, which on the table is %s", af.Name, id, name))
		}
	}
	if len(wrong) == 0 {
		return nil
	}
	sort.Strings(wrong)
	return fmt.Errorf("FIELD_ID_MISMATCH: the file's field ids do not name the table's columns:\n  %s\n"+
		"  A reader trusts a file's ids over the table's name mapping, so this file would be read as the wrong "+
		"columns. Write it without field ids, or with the table's own.", strings.Join(wrong, "\n  "))
}
