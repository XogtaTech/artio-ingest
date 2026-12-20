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
	f, err := os.Open(local) // #nosec G304 -- parquetPath is the first -input-manifest data file (createFrom/batchLocal in main.go); localFile returns ok=false for object-store URIs, so only a local file is opened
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
		raw, has := af.Metadata.GetValue(fieldIDMetaKey)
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

// FileColumnsMissingFrom names the top-level columns a written file carries
// that the table does not, case-insensitively.
//
// The manifest's fields are the source's, and drift is judged against them;
// the file is what is committed, and it can carry more — the columns the
// contract added, the business day above all. A table that lacks one of
// those refuses the commit at the name mapping, after the upload, so the
// question is asked of the file before the load rather than of the manifest
// alone.
func FileColumnsMissingFrom(parquetPath string, fields []SchemaField) ([]string, error) {
	local, ok := localFile(parquetPath)
	if !ok {
		return nil, nil
	}
	f, err := os.Open(local) // #nosec G304 -- parquetPath is paths[0] from fileColumnsFollow, the first -input-manifest data file; localFile returns ok=false for object-store URIs
	if err != nil {
		return nil, fmt.Errorf("open %s to read its columns: %w", local, err)
	}
	defer f.Close()
	pf, err := file.NewParquetReader(f)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", parquetPath, err)
	}
	defer pf.Close()
	reader, err := pqarrow.NewFileReader(pf, pqarrow.ArrowReadProperties{}, memory.DefaultAllocator)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", parquetPath, err)
	}
	sch, err := reader.Schema()
	if err != nil {
		return nil, fmt.Errorf("schema of %s: %w", parquetPath, err)
	}
	have := map[string]bool{}
	for _, tf := range fields {
		have[strings.ToUpper(tf.Name)] = true
	}
	var missing []string
	for _, af := range sch.Fields() {
		if !have[strings.ToUpper(af.Name)] {
			missing = append(missing, af.Name)
		}
	}
	sort.Strings(missing)
	return missing, nil
}
