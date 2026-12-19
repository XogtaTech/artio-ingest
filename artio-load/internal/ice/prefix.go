package ice

import (
	"errors"
	"fmt"
	"net/url"
	"strings"

	"github.com/xogtatech/artio-ingest/third_party/iceberg-go/catalog"
)

// Where a run's files land, when the answer is "wherever the table lives".
//
// A literal -object-prefix is a decision the operator makes: the files go to
// that bucket and prefix, and the catalog is then told about them by
// reference. Some catalogs do not leave that decision open. A Unity Catalog
// managed Iceberg table has a storage location Unity itself chose, and its
// REST write path accepts files under that location and nothing else — so a
// prefix pointing anywhere the caller likes is not a configuration Unity has,
// and the commit is refused after the bytes have already been copied.
//
// @table is the prefix that says so: resolve the destination's own location
// from the catalog and land underneath it. It is not Unity-specific — any
// catalog can answer the question — but Unity is why it has to exist.

// TablePrefix is the -object-prefix value meaning "under the table's own
// location", rather than a literal URI.
const TablePrefix = "@table"

// IsTablePrefix reports whether an -object-prefix asks to follow the table.
func IsTablePrefix(prefix string) bool {
	return strings.EqualFold(strings.TrimSpace(prefix), TablePrefix)
}

// DataLocator is the slice of *Handle that resolving @table needs: what the
// catalog says about where this table's files belong. An interface rather
// than the Handle itself so the resolution can be tested without a catalog —
// the part worth testing is the decision, not iceberg-go's accessors.
type DataLocator interface {
	// Location is the table's root location, as the catalog reports it.
	Location() string
	// DataLocation is where new data files go under that root.
	DataLocation() string
}

// LandingPrefix turns an -object-prefix into the prefix files actually land
// under.
//
// A literal prefix passes through with its trailing slash trimmed, exactly as
// before. @table is answered from the table, which is why the caller must
// have opened it first — and, when the contract asked for the table to be
// created, must have created it first, because the location is assigned by
// the catalog at creation and cannot be known before.
func LandingPrefix(prefix string, tbl DataLocator) (string, error) {
	if !IsTablePrefix(prefix) {
		return strings.TrimRight(strings.TrimSpace(prefix), "/"), nil
	}
	if tbl == nil {
		return "", fmt.Errorf(
			"-object-prefix %s needs the destination table, and none was opened", TablePrefix)
	}
	loc := strings.TrimSpace(tbl.Location())
	if loc == "" {
		return "", fmt.Errorf(
			"-object-prefix %s: the catalog reports no location for this table, so "+
				"there is nowhere to land the files; give a literal prefix instead",
			TablePrefix)
	}
	// A location that is neither a URI nor an absolute path is not somewhere
	// a file can be written, and joining names onto it would produce paths
	// that fail one at a time during the push rather than once, here.
	if !isLocation(loc) {
		return "", fmt.Errorf(
			"-object-prefix %s: the catalog reports the table's location as %q, "+
				"which is neither a URI nor an absolute path", TablePrefix, loc)
	}
	landed := strings.TrimRight(strings.TrimSpace(tbl.DataLocation()), "/")
	if landed == "" {
		return "", fmt.Errorf(
			"-object-prefix %s: the table at %s reports no data location", TablePrefix, loc)
	}
	return landed, nil
}

// isLocation reports whether loc names somewhere files can be written: an
// absolute path, or a URI with a scheme and either an authority
// (s3://bucket/..., hdfs://nameservice1/...) or an absolute path.
//
// The last form is Hadoop's own spelling of a path with no authority, and a
// Hive Metastore hands it back as a database's location whenever the
// warehouse is on the default filesystem: file:/warehouse/db.db, or
// hdfs:/warehouse/... on a cluster whose fs.defaultFS supplies the namenode.
func isLocation(loc string) bool {
	if strings.HasPrefix(loc, "/") {
		return true
	}
	u, err := url.Parse(loc)
	if err != nil || u.Scheme == "" {
		return false
	}
	return u.Host != "" || strings.HasPrefix(u.Path, "/")
}

// IsTableNotFound reports whether err is the catalog saying it has no such
// table, rather than a failure to ask.
//
// The sentinel first, and the message text after it, because only the REST
// catalog wraps the sentinel — Glue, SQL and Hive phrase "no such table"
// their own way, and this is the same broad reading TableSchema has always
// done when deciding that "not there" is an answer rather than an error.
func IsTableNotFound(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, catalog.ErrNoSuchTable) {
		return true
	}
	low := strings.ToLower(err.Error())
	return strings.Contains(low, "nosuchtable") ||
		strings.Contains(low, "does not exist") ||
		strings.Contains(low, "not found")
}
