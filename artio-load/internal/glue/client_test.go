package glue

import (
	"context"
	"errors"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	awsglue "github.com/aws/aws-sdk-go-v2/service/glue"
	gluetypes "github.com/aws/aws-sdk-go-v2/service/glue/types"
)

// UpdateTable replaces the table definition wholesale, so these tests are less
// about "does it write the tag" and more about "does it destroy anything on the
// way through". That is the failure that would matter.

type fakeGlue struct {
	table   *gluetypes.Table
	updated *gluetypes.TableInput
	getErr  error
	putErr  error
	gets    int
	updates int
}

func (f *fakeGlue) GetTable(_ context.Context, _ *awsglue.GetTableInput, _ ...func(*awsglue.Options)) (*awsglue.GetTableOutput, error) {
	f.gets++
	if f.getErr != nil {
		return nil, f.getErr
	}
	return &awsglue.GetTableOutput{Table: f.table}, nil
}

func (f *fakeGlue) UpdateTable(_ context.Context, in *awsglue.UpdateTableInput, _ ...func(*awsglue.Options)) (*awsglue.UpdateTableOutput, error) {
	f.updates++
	if f.putErr != nil {
		return nil, f.putErr
	}
	f.updated = in.TableInput
	return &awsglue.UpdateTableOutput{}, nil
}

func icebergTable() *gluetypes.Table {
	return &gluetypes.Table{
		Name:        aws.String("customers"),
		Description: aws.String("customer master"),
		Owner:       aws.String("data-eng"),
		TableType:   aws.String("EXTERNAL_TABLE"),
		Parameters: map[string]string{
			"table_type":        "ICEBERG",
			"metadata_location": "s3://bucket/warehouse/customers/metadata/00001.json",
		},
		StorageDescriptor: &gluetypes.StorageDescriptor{
			Location: aws.String("s3://bucket/warehouse/customers"),
			Columns: []gluetypes.Column{
				{Name: aws.String("customer_id"), Type: aws.String("string"),
					Parameters: map[string]string{"comment": "surrogate key"}},
				{Name: aws.String("card_number"), Type: aws.String("string")},
				{Name: aws.String("notes"), Type: aws.String("string")},
			},
		},
		PartitionKeys: []gluetypes.Column{
			{Name: aws.String("birth_date"), Type: aws.String("date")},
		},
	}
}

func TestIcebergMetadataLocationSurvives(t *testing.T) {
	// The field whose loss would be catastrophic and silent: metadata_location
	// is what connects the Glue entry to the Iceberg table it describes.
	f := &fakeGlue{table: icebergTable()}
	c := NewClientWithAPI(f, "")

	if _, _, err := c.SetColumnParameters(context.Background(), "raw", "customers",
		[]Column{{Name: "card_number", Class: "pci", Mode: "vault-token"}}); err != nil {
		t.Fatalf("set: %v", err)
	}
	got := f.updated.Parameters["metadata_location"]
	if got != "s3://bucket/warehouse/customers/metadata/00001.json" {
		t.Fatalf("metadata_location = %q", got)
	}
	if f.updated.Parameters["table_type"] != "ICEBERG" {
		t.Error("table_type lost")
	}
}

func TestTableLevelFieldsSurvive(t *testing.T) {
	f := &fakeGlue{table: icebergTable()}
	c := NewClientWithAPI(f, "")
	if _, _, err := c.SetColumnParameters(context.Background(), "raw", "customers",
		[]Column{{Name: "card_number", Class: "pci", Mode: "vault-token"}}); err != nil {
		t.Fatalf("set: %v", err)
	}
	if aws.ToString(f.updated.Description) != "customer master" {
		t.Error("description lost")
	}
	if aws.ToString(f.updated.Owner) != "data-eng" {
		t.Error("owner lost")
	}
	if aws.ToString(f.updated.TableType) != "EXTERNAL_TABLE" {
		t.Error("table type lost")
	}
	if f.updated.StorageDescriptor == nil ||
		aws.ToString(f.updated.StorageDescriptor.Location) != "s3://bucket/warehouse/customers" {
		t.Error("storage location lost")
	}
}

func TestOtherToolsColumnParametersSurvive(t *testing.T) {
	f := &fakeGlue{table: icebergTable()}
	c := NewClientWithAPI(f, "")
	if _, _, err := c.SetColumnParameters(context.Background(), "raw", "customers",
		[]Column{{Name: "customer_id", Class: "pii", Mode: "none"}}); err != nil {
		t.Fatalf("set: %v", err)
	}
	for _, col := range f.updated.StorageDescriptor.Columns {
		if aws.ToString(col.Name) == "customer_id" {
			if col.Parameters["comment"] != "surrogate key" {
				t.Fatalf("another tool's parameter was dropped: %v", col.Parameters)
			}
			if col.Parameters[ClassKey] != "pii" {
				t.Fatalf("classification not written: %v", col.Parameters)
			}
			return
		}
	}
	t.Fatal("customer_id not found in the update")
}

func TestPartitionKeysAreClassifiedToo(t *testing.T) {
	// A partition column can be personal data — a date of birth used as a
	// partition is exactly the case — and it lives in a different list.
	f := &fakeGlue{table: icebergTable()}
	c := NewClientWithAPI(f, "")
	if _, _, err := c.SetColumnParameters(context.Background(), "raw", "customers",
		[]Column{{Name: "birth_date", Class: "pii", Mode: "none"}}); err != nil {
		t.Fatalf("set: %v", err)
	}
	if len(f.updated.PartitionKeys) != 1 {
		t.Fatalf("partition keys lost: %v", f.updated.PartitionKeys)
	}
	if f.updated.PartitionKeys[0].Parameters[ClassKey] != "pii" {
		t.Fatalf("partition column not classified: %v", f.updated.PartitionKeys[0].Parameters)
	}
}

func TestUnclassifiedColumnsAreLeftAlone(t *testing.T) {
	f := &fakeGlue{table: icebergTable()}
	c := NewClientWithAPI(f, "")
	if _, _, err := c.SetColumnParameters(context.Background(), "raw", "customers",
		[]Column{{Name: "card_number", Class: "pci", Mode: "vault-token"}}); err != nil {
		t.Fatalf("set: %v", err)
	}
	for _, col := range f.updated.StorageDescriptor.Columns {
		if aws.ToString(col.Name) == "notes" {
			if len(col.Parameters) != 0 {
				t.Fatalf("an unclassified column gained parameters: %v", col.Parameters)
			}
		}
	}
}

func TestNoChangeSendsNoUpdate(t *testing.T) {
	// UpdateTable rewrites the table definition, so an unnecessary call is a
	// needless chance to clobber something and, on an Iceberg table, a
	// needless conflict with whatever else is committing.
	table := icebergTable()
	table.StorageDescriptor.Columns[1].Parameters = map[string]string{
		ClassKey: "pci", ProtectionKey: "vault-token",
	}
	f := &fakeGlue{table: table}
	c := NewClientWithAPI(f, "")

	changed, sent, err := c.SetColumnParameters(context.Background(), "raw", "customers",
		[]Column{{Name: "card_number", Class: "pci", Mode: "vault-token"}})
	if err != nil {
		t.Fatalf("set: %v", err)
	}
	if changed != 0 || sent {
		t.Fatalf("an unchanged classification sent an update (changed=%d sent=%v)", changed, sent)
	}
	if f.updates != 0 {
		t.Fatalf("UpdateTable called %d times", f.updates)
	}
}

func TestDeclassifiedColumnLosesItsParameters(t *testing.T) {
	table := icebergTable()
	table.StorageDescriptor.Columns[2].Parameters = map[string]string{
		ClassKey: "pii", ProtectionKey: "none", "comment": "free text",
	}
	f := &fakeGlue{table: table}
	c := NewClientWithAPI(f, "")

	// notes is no longer in the classification.
	if _, _, err := c.SetColumnParameters(context.Background(), "raw", "customers",
		[]Column{{Name: "card_number", Class: "pci", Mode: "vault-token"}}); err != nil {
		t.Fatalf("set: %v", err)
	}
	for _, col := range f.updated.StorageDescriptor.Columns {
		if aws.ToString(col.Name) == "notes" {
			if _, present := col.Parameters[ClassKey]; present {
				t.Error("a declassified column kept its classification")
			}
			if col.Parameters["comment"] != "free text" {
				t.Error("declassifying dropped an unrelated parameter")
			}
			return
		}
	}
	t.Fatal("notes not found")
}

func TestGetFailureDoesNotAttemptAnUpdate(t *testing.T) {
	// Updating from a table we could not read would write a definition we
	// never saw.
	f := &fakeGlue{getErr: errors.New("AccessDeniedException: glue:GetTable")}
	c := NewClientWithAPI(f, "")
	_, _, err := c.SetColumnParameters(context.Background(), "raw", "customers",
		[]Column{{Name: "a", Class: "pii", Mode: "fpe"}})
	if err == nil {
		t.Fatal("a failed GetTable was ignored")
	}
	if f.updates != 0 {
		t.Fatal("UpdateTable was attempted after a failed read")
	}
}

func TestCatalogIDIsPassedWhenSet(t *testing.T) {
	// A Glue catalog in another account is addressed by catalog id; getting it
	// wrong writes to the wrong account rather than failing.
	var gotGet, gotUpdate *string
	f := &fakeGlue{table: icebergTable()}
	c := NewClientWithAPI(&catalogSpy{inner: f, get: &gotGet, update: &gotUpdate}, "123456789012")
	if _, _, err := c.SetColumnParameters(context.Background(), "raw", "customers",
		[]Column{{Name: "card_number", Class: "pci", Mode: "vault-token"}}); err != nil {
		t.Fatalf("set: %v", err)
	}
	if aws.ToString(gotGet) != "123456789012" || aws.ToString(gotUpdate) != "123456789012" {
		t.Fatalf("catalog id not passed: get=%v update=%v", gotGet, gotUpdate)
	}
}

type catalogSpy struct {
	inner       GlueAPI
	get, update **string
}

func (s *catalogSpy) GetTable(ctx context.Context, in *awsglue.GetTableInput, o ...func(*awsglue.Options)) (*awsglue.GetTableOutput, error) {
	*s.get = in.CatalogId
	return s.inner.GetTable(ctx, in, o...)
}

func (s *catalogSpy) UpdateTable(ctx context.Context, in *awsglue.UpdateTableInput, o ...func(*awsglue.Options)) (*awsglue.UpdateTableOutput, error) {
	*s.update = in.CatalogId
	return s.inner.UpdateTable(ctx, in, o...)
}

func TestSplitTable(t *testing.T) {
	db, name, err := SplitTable("raw.customers")
	if err != nil || db != "raw" || name != "customers" {
		t.Fatalf("split = %q/%q err=%v", db, name, err)
	}
	for _, bad := range []string{"customers", "a.b.c", ".customers", "raw."} {
		if _, _, err := SplitTable(bad); err == nil {
			t.Errorf("%q was accepted", bad)
		}
	}
}

func TestIsIcebergDetection(t *testing.T) {
	if !IsIceberg(map[string]string{"table_type": "ICEBERG"}) {
		t.Error("an Iceberg table was not detected")
	}
	// Glue's own tooling has written this key in mixed case.
	if !IsIceberg(map[string]string{"table_type": "iceberg"}) {
		t.Error("case-differing table_type was not detected")
	}
	if IsIceberg(map[string]string{"table_type": "EXTERNAL_TABLE"}) {
		t.Error("a Hive table was reported as Iceberg")
	}
	if IsIceberg(nil) {
		t.Error("a table with no parameters was reported as Iceberg")
	}
}

func TestIcebergBackingIsRecordedForTheCaller(t *testing.T) {
	// The caller says so at runtime, because these parameters do not survive
	// the next Iceberg commit and metadata that is intermittently missing is
	// worse than metadata that is absent with an explanation.
	f := &fakeGlue{table: icebergTable()}
	c := NewClientWithAPI(f, "")
	if _, _, err := c.SetColumnParameters(context.Background(), "raw", "customers",
		[]Column{{Name: "card_number", Class: "pci", Mode: "vault-token"}}); err != nil {
		t.Fatalf("set: %v", err)
	}
	if !c.LastTableWasIceberg() {
		t.Fatal("Iceberg backing not reported to the caller")
	}
}

func TestHiveTableIsNotReportedAsIceberg(t *testing.T) {
	table := icebergTable()
	table.Parameters = map[string]string{"classification": "parquet"}
	f := &fakeGlue{table: table}
	c := NewClientWithAPI(f, "")
	if _, _, err := c.SetColumnParameters(context.Background(), "raw", "customers",
		[]Column{{Name: "card_number", Class: "pci", Mode: "vault-token"}}); err != nil {
		t.Fatalf("set: %v", err)
	}
	if c.LastTableWasIceberg() {
		t.Fatal("a non-Iceberg table was reported as Iceberg")
	}
}

func TestArchivingIsSkipped(t *testing.T) {
	// A table is capped at 100,000 versions, and a classification republished
	// on every ingest would spend that budget on metadata that rarely changes.
	var skip *bool
	f := &fakeGlue{table: icebergTable()}
	c := NewClientWithAPI(&archiveSpy{inner: f, skip: &skip}, "")
	if _, _, err := c.SetColumnParameters(context.Background(), "raw", "customers",
		[]Column{{Name: "card_number", Class: "pci", Mode: "vault-token"}}); err != nil {
		t.Fatalf("set: %v", err)
	}
	if skip == nil || !*skip {
		t.Fatalf("SkipArchive = %v, want true", skip)
	}
}

type archiveSpy struct {
	inner GlueAPI
	skip  **bool
}

func (s *archiveSpy) GetTable(ctx context.Context, in *awsglue.GetTableInput, o ...func(*awsglue.Options)) (*awsglue.GetTableOutput, error) {
	return s.inner.GetTable(ctx, in, o...)
}

func (s *archiveSpy) UpdateTable(ctx context.Context, in *awsglue.UpdateTableInput, o ...func(*awsglue.Options)) (*awsglue.UpdateTableOutput, error) {
	*s.skip = in.SkipArchive
	return s.inner.UpdateTable(ctx, in, o...)
}

func TestIcebergFieldParametersAreNotDisturbed(t *testing.T) {
	// Iceberg writes iceberg.field.id / .optional / .current on every column.
	// They are not ours, so they must come back unchanged — clobbering them
	// would corrupt the mapping between Glue columns and Iceberg field ids.
	table := icebergTable()
	table.StorageDescriptor.Columns[1].Parameters = map[string]string{
		"iceberg.field.id":       "2",
		"iceberg.field.optional": "true",
		"iceberg.field.current":  "true",
	}
	f := &fakeGlue{table: table}
	c := NewClientWithAPI(f, "")
	if _, _, err := c.SetColumnParameters(context.Background(), "raw", "customers",
		[]Column{{Name: "card_number", Class: "pci", Mode: "vault-token"}}); err != nil {
		t.Fatalf("set: %v", err)
	}
	for _, col := range f.updated.StorageDescriptor.Columns {
		if aws.ToString(col.Name) != "card_number" {
			continue
		}
		for key, want := range map[string]string{
			"iceberg.field.id": "2", "iceberg.field.optional": "true", "iceberg.field.current": "true",
		} {
			if col.Parameters[key] != want {
				t.Errorf("%s = %q, want %q", key, col.Parameters[key], want)
			}
		}
		if col.Parameters[ClassKey] != "pci" {
			t.Error("classification not written alongside Iceberg's parameters")
		}
		return
	}
	t.Fatal("card_number not found")
}
