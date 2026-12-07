package ice

import (
	"context"
	"errors"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/third_party/iceberg-go"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog"
	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/table"
)

// raceCatalog is a catalog where another run creates the namespace between
// this run's check and its create: the create is refused with an error that
// does not say "exists", the way the Iceberg REST fixture refuses it.
type raceCatalog struct {
	catalog.Catalog
	created      bool
	createErr    error
	tableCreated bool
}

func (c *raceCatalog) CheckNamespaceExists(context.Context, table.Identifier) (bool, error) {
	return c.created, nil
}

func (c *raceCatalog) CreateNamespace(context.Context, table.Identifier, iceberg.Properties) error {
	c.created = true // the other run's create, which won
	return c.createErr
}

func (c *raceCatalog) CreateTable(context.Context, table.Identifier, *iceberg.Schema, ...catalog.CreateTableOpt) (*table.Table, error) {
	c.tableCreated = true
	return nil, nil
}

func TestCreateWhenAnotherRunCreatedTheNamespaceFirst(t *testing.T) {
	schema := iceberg.NewSchema(0, iceberg.NestedField{ID: 1, Name: "id", Type: iceberg.PrimitiveTypes.Int64, Required: true})
	cat := &raceCatalog{createErr: errors.New("UncheckedSQLException: Failed to execute: INSERT INTO iceberg_namespace_properties")}
	if err := Create(context.Background(), cat, "bank.bsl_atm", schema); err != nil {
		t.Fatalf("create after a lost namespace race: %v", err)
	}
	if !cat.tableCreated {
		t.Fatal("the table was not created")
	}
}

// noNamespaceCatalog refuses the create and still has no namespace: a real
// failure, which must still be reported.
type noNamespaceCatalog struct{ raceCatalog }

func (c *noNamespaceCatalog) CreateNamespace(context.Context, table.Identifier, iceberg.Properties) error {
	return errors.New("403 Forbidden: not allowed to create namespaces")
}

func TestCreateStillFailsWhenTheNamespaceCannotBeMade(t *testing.T) {
	schema := iceberg.NewSchema(0, iceberg.NestedField{ID: 1, Name: "id", Type: iceberg.PrimitiveTypes.Int64, Required: true})
	err := Create(context.Background(), &noNamespaceCatalog{}, "bank.bsl_atm", schema)
	if err == nil || !strings.Contains(err.Error(), "create namespace bank") {
		t.Fatalf("a refused namespace with none there: %v", err)
	}
}
