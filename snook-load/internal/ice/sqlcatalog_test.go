package ice

import (
	"context"
	"path/filepath"
	"strings"
	"testing"
)

// The sql catalog can be constructed.
//
// It was offered by -catalog-provider for as long as it had existed and could
// not be built: every attempt ended at
//
//	sql: unknown driver "sqlite" (forgotten import?)
//
// The provider was registered, its properties were `sql.driver` and
// `sql.dialect` rather than anything the flag help mentioned, and no driver was
// linked into the binary — so there was no combination of flags that worked. A
// capability offered to an operator who discovers at the point of use that it
// does not exist is worse than one that was never offered.
//
// This test is what stops that returning. It needs no server, no container and
// no CGO: the catalog is a file, which is the whole point of having it.
func TestTheSQLCatalogCanBeOpened(t *testing.T) {
	dir := t.TempDir()
	props := map[string]string{
		"sql.driver":  "sqlite",
		"sql.dialect": "sqlite",
		"warehouse":   "file://" + filepath.Join(dir, "warehouse"),
	}

	// Open on a table that is not there yet: the catalog has to be reachable
	// for the answer to be "no such table" rather than "no such driver", and
	// distinguishing those two is exactly what the qualification exercise
	// needed and could not get.
	_, err := Open(context.Background(), "sql", "file:"+filepath.Join(dir, "catalog.db"),
		"ns.absent", props)
	if err == nil {
		t.Fatal("opening a table that does not exist returned no error")
	}
	if strings.Contains(err.Error(), "unknown driver") {
		t.Fatalf("no SQL driver is linked in: %v", err)
	}
	if !strings.Contains(strings.ToLower(err.Error()), "table") {
		t.Errorf("the catalog was reached but the error is not about the table: %v", err)
	}
}

// The properties it needs are the ones upstream names, and they are not the
// ones the flag help suggests. Written down here because the names cost an
// afternoon to find: they are `sql.driver` and `sql.dialect`, not `driver` and
// `dialect`, and the failure without them names neither.
func TestTheSQLCatalogNeedsItsDriverNamed(t *testing.T) {
	dir := t.TempDir()
	_, err := Open(context.Background(), "sql", "file:"+filepath.Join(dir, "catalog.db"),
		"ns.absent", map[string]string{})
	if err == nil {
		t.Fatal("a catalog with no driver property opened successfully")
	}
	if !strings.Contains(err.Error(), "driver") {
		t.Errorf("the refusal does not mention the missing driver: %v", err)
	}
}
