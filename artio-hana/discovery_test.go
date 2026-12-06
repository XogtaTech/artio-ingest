package hana

import (
	"context"
	"database/sql/driver"
	"reflect"
	"strings"
	"testing"

	connect "github.com/XogtaTech/artio-connect"
)

const (
	tablesSQL = "SELECT SCHEMA_NAME, TABLE_NAME FROM SYS.TABLES WHERE IS_SYSTEM_TABLE = 'FALSE' ORDER BY SCHEMA_NAME, TABLE_NAME"
	viewsSQL  = "SELECT SCHEMA_NAME, VIEW_NAME FROM SYS.VIEWS ORDER BY SCHEMA_NAME, VIEW_NAME"
	pkSQL     = "SELECT TABLE_NAME, COLUMN_NAME FROM SYS.CONSTRAINTS WHERE SCHEMA_NAME = ? AND IS_PRIMARY_KEY = 'TRUE' ORDER BY TABLE_NAME, POSITION"
	nnSQL     = "SELECT TABLE_NAME, COLUMN_NAME FROM SYS.TABLE_COLUMNS WHERE SCHEMA_NAME = ? AND IS_NULLABLE = 'FALSE' ORDER BY TABLE_NAME, POSITION"
)

func discoveryCfg(opts map[string]string) connect.Config {
	o := map[string]string{"host": "hana.example:30015", "user": "ARTIO"}
	for k, v := range opts {
		o[k] = v
	}
	return connect.Config{Kind: "hana", Options: o, Credential: func() (string, error) { return "s3cr3t@/pass", nil }}
}

func TestTablesLeavesOutHANAsOwnSchemas(t *testing.T) {
	setScript(tablesSQL, script{cols: []string{"SCHEMA_NAME", "TABLE_NAME"}, rows: [][]driver.Value{
		{"EMR", "PATIENT"}, {"SYS", "TABLES"}, {"_SYS_REPO", "OBJECTS"}, {"SAPABAP1", "BKPF"},
	}})
	setScript(viewsSQL, script{cols: []string{"SCHEMA_NAME", "VIEW_NAME"}, rows: [][]driver.Value{
		{"EMR", "OPEN_CLAIMS"}, {"SYS", "M_TABLES"},
	}})
	got, err := Tables(context.Background(), discoveryCfg(nil))
	if err != nil {
		t.Fatal(err)
	}
	want := []connect.Table{{Schema: "EMR", Name: "PATIENT", Kind: "table"}, {Schema: "SAPABAP1", Name: "BKPF", Kind: "table"},
		{Schema: "EMR", Name: "OPEN_CLAIMS", Kind: "view"}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("tables:\n got %v\nwant %v", got, want)
	}
	got, err = Tables(context.Background(), discoveryCfg(map[string]string{"schema": "SAPABAP1"}))
	if err != nil || len(got) != 1 || got[0].Name != "BKPF" {
		t.Fatalf("tables of SAPABAP1 only: %v %v", got, err)
	}
}

func TestKeysInKeyOrderWithNotNull(t *testing.T) {
	setScript(pkSQL, script{cols: []string{"TABLE_NAME", "COLUMN_NAME"}, rows: [][]driver.Value{
		{"BKPF", "MANDT"}, {"BKPF", "BUKRS"}, {"BKPF", "BELNR"}, {"PATIENT", "PATIENT_ID"},
	}})
	setScript(nnSQL, script{cols: []string{"TABLE_NAME", "COLUMN_NAME"}, rows: [][]driver.Value{
		{"BKPF", "MANDT"}, {"NOTE", "NOTE_ID"},
	}})
	got, err := Keys(context.Background(), discoveryCfg(nil), "SAPABAP1")
	if err != nil {
		t.Fatal(err)
	}
	want := []connect.TableKeys{
		{Schema: "SAPABAP1", Name: "BKPF", PrimaryKey: []string{"MANDT", "BUKRS", "BELNR"}, NotNull: []string{"MANDT"}},
		{Schema: "SAPABAP1", Name: "PATIENT", PrimaryKey: []string{"PATIENT_ID"}},
		{Schema: "SAPABAP1", Name: "NOTE", NotNull: []string{"NOTE_ID"}},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("keys:\n got %+v\nwant %+v", got, want)
	}
}

func TestKeysRefusesASchemaThatIsNotAName(t *testing.T) {
	if _, err := Keys(context.Background(), discoveryCfg(nil), "X'; DROP"); err == nil || !strings.Contains(err.Error(), "not a schema name") {
		t.Fatalf("a schema that is not a name: %v", err)
	}
}

func TestRegistrationOffersDiscovery(t *testing.T) {
	r, err := connect.Lookup("hana")
	if err != nil || r.Tables == nil || r.Keys == nil {
		t.Fatalf("hana registers without discovery: %v", err)
	}
}
