package glue

import (
	"context"
	"fmt"
	"strings"

	"github.com/aws/aws-sdk-go-v2/aws"
	awsconfig "github.com/aws/aws-sdk-go-v2/config"
	awsglue "github.com/aws/aws-sdk-go-v2/service/glue"
	gluetypes "github.com/aws/aws-sdk-go-v2/service/glue/types"
)

// Writing column parameters into the Glue Data Catalog.
//
// Glue has no "update this one column" call. The only way in is UpdateTable,
// which replaces the table definition wholesale, so every write here is a
// read-modify-write: fetch the table, change the columns we mean to change,
// send everything else back exactly as it came. A field dropped on the way
// through is deleted from the catalog, which makes carelessness here
// destructive rather than merely wrong.

// Client updates column parameters on a Glue table.
type Client struct {
	api       GlueAPI
	catalogID string
}

// GlueAPI is the slice of Glue this package uses, so the read-modify-write can
// be tested without AWS.
type GlueAPI interface {
	GetTable(ctx context.Context, in *awsglue.GetTableInput, opts ...func(*awsglue.Options)) (*awsglue.GetTableOutput, error)
	UpdateTable(ctx context.Context, in *awsglue.UpdateTableInput, opts ...func(*awsglue.Options)) (*awsglue.UpdateTableOutput, error)
}

// NewClient builds a Glue client from the default credential chain.
//
// region and catalog id come from catalog properties when set: a Glue catalog
// in another account is addressed by catalog id, and getting that wrong writes
// to the wrong account's catalog rather than failing.
func NewClient(ctx context.Context, region, catalogID string) (*Client, error) {
	var opts []func(*awsconfig.LoadOptions) error
	if region != "" {
		opts = append(opts, awsconfig.WithRegion(region))
	}
	cfg, err := awsconfig.LoadDefaultConfig(ctx, opts...)
	if err != nil {
		return nil, fmt.Errorf("load AWS configuration: %w", err)
	}
	return &Client{api: awsglue.NewFromConfig(cfg), catalogID: catalogID}, nil
}

// NewClientWithAPI is for tests.
func NewClientWithAPI(api GlueAPI, catalogID string) *Client {
	return &Client{api: api, catalogID: catalogID}
}

// SetColumnParameters applies the classification to a Glue table's columns.
//
// Returns the number of columns whose parameters changed, and whether an
// update was sent at all.
func (c *Client) SetColumnParameters(ctx context.Context, database, table string, cols []Column) (int, bool, error) {
	var catalogID *string
	if c.catalogID != "" {
		catalogID = aws.String(c.catalogID)
	}

	current, err := c.api.GetTable(ctx, &awsglue.GetTableInput{
		CatalogId:    catalogID,
		DatabaseName: aws.String(database),
		Name:         aws.String(table),
	})
	if err != nil {
		return 0, false, fmt.Errorf("get glue table %s.%s: %w", database, table, err)
	}
	if current.Table == nil {
		return 0, false, fmt.Errorf("glue table %s.%s has no definition", database, table)
	}

	wanted := make(map[string]Column, len(cols))
	for _, col := range cols {
		wanted[strings.ToLower(col.Name)] = col
	}

	input := tableInputFrom(current.Table)
	changed := 0

	// Partition keys are columns too, and a partition column can be personal
	// data — a date of birth used as a partition is exactly the case. Both
	// lists are walked so classification does not silently stop at the
	// partition boundary.
	for _, columns := range [][]gluetypes.Column{
		columnsOf(input.StorageDescriptor),
		input.PartitionKeys,
	} {
		for i := range columns {
			name := aws.ToString(columns[i].Name)
			var col *Column
			if found, ok := wanted[strings.ToLower(name)]; ok {
				col = &found
			}
			desired := Apply(columns[i].Parameters, col)
			if !Changed(columns[i].Parameters, desired) {
				continue
			}
			columns[i].Parameters = desired
			changed++
		}
	}

	if changed == 0 {
		return 0, false, nil
	}
	if _, err := c.api.UpdateTable(ctx, &awsglue.UpdateTableInput{
		CatalogId:    catalogID,
		DatabaseName: aws.String(database),
		TableInput:   input,
	}); err != nil {
		return 0, false, fmt.Errorf("update glue table %s.%s: %w", database, table, err)
	}
	return changed, true, nil
}

func columnsOf(sd *gluetypes.StorageDescriptor) []gluetypes.Column {
	if sd == nil {
		return nil
	}
	return sd.Columns
}

// tableInputFrom copies a fetched Table into the TableInput shape UpdateTable
// requires.
//
// Every field is carried across deliberately. UpdateTable is a replacement, not
// a patch, so a field omitted here is a field erased in the catalog — and the
// ones that matter are not obvious: an Iceberg table's Parameters carry
// metadata_location, and losing that detaches the Glue entry from the table it
// describes.
func tableInputFrom(t *gluetypes.Table) *gluetypes.TableInput {
	return &gluetypes.TableInput{
		Name:              t.Name,
		Description:       t.Description,
		Owner:             t.Owner,
		LastAccessTime:    t.LastAccessTime,
		LastAnalyzedTime:  t.LastAnalyzedTime,
		Retention:         t.Retention,
		StorageDescriptor: t.StorageDescriptor,
		PartitionKeys:     t.PartitionKeys,
		ViewOriginalText:  t.ViewOriginalText,
		ViewExpandedText:  t.ViewExpandedText,
		TableType:         t.TableType,
		Parameters:        t.Parameters,
		TargetTable:       t.TargetTable,
	}
}

// SplitTable splits a two-part Glue table identifier.
func SplitTable(table string) (database, name string, err error) {
	parts := strings.Split(table, ".")
	if len(parts) != 2 {
		return "", "", fmt.Errorf(
			"Glue column parameters need a two-part table (database.table), got %q", table)
	}
	if parts[0] == "" || parts[1] == "" {
		return "", "", fmt.Errorf("table %q has an empty part", table)
	}
	return parts[0], parts[1], nil
}
