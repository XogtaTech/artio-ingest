package runner

import (
	// #nosec G501 -- md5 is used only in newDigest, when the sender's control file (-marker) gives an md5 digest of the data file to reconcile; an integrity check the sender chose, not authentication (see artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
	"crypto/md5"
	// #nosec G505 -- sha1 is used only in newDigest, when the sender's control file (-marker) gives a sha1 digest of the data file to reconcile; an integrity check the sender chose, not authentication (see artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
	"crypto/sha1"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"hash"
	"hash/crc32"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// A control file — the marker a sender writes after the data file, whose
// arrival means "complete, run" — is where a feed says what it sent: which
// file, for which day, and what to reconcile it against. artio-run reads
// it with -marker: the data file it names becomes the run's source, the
// size and digests are checked before a byte is decoded, and the record
// count is checked after the extract. A marker that promises 500,000
// records and a file that holds 499,998 is a failed run, not a warning:
// the sender said what was complete, and it was not.
//
// Every reconciliation field is optional; a marker with none of them is
// just the event. What a sender can offer:
//
//	data_file | file            the data file, relative to the marker or absolute
//	business_date | effective_date | as_of
//	                            the day the data is for: ${run.business_date}
//	                            in computed columns, and on the run manifest
//	records | record_count      how many records the extract must read
//	bytes | size                the data file's length
//	sha256 | md5 | sha1 | crc32 a digest of the data file, hex
//	checksum + algorithm        the same, for senders that name the algorithm
//
// Every check that ran, with what was expected and what was found, is in
// the run manifest under "reconciliation", on success and on failure.
// Nested values are ignored; the run's other parameters come from the
// orchestrator, which read the same file.
type Marker struct {
	Path         string            `json:"path"`
	DataFile     string            `json:"data_file,omitempty"`
	BusinessDate string            `json:"business_date,omitempty"`
	Records      *int64            `json:"records,omitempty"`
	Bytes        *int64            `json:"bytes,omitempty"`
	Digests      map[string]string `json:"digests,omitempty"`
}

// Check is one reconciliation: what the marker said against what the run
// found.
type Check struct {
	Check    string `json:"check"`
	Expected string `json:"expected"`
	Actual   string `json:"actual"`
	OK       bool   `json:"ok"`
}

// Reconciliation is every check a run made against its control file.
type Reconciliation struct {
	Checks []Check `json:"checks"`
	OK     bool    `json:"ok"`
}

func (r *Reconciliation) add(checks ...Check) {
	r.Checks = append(r.Checks, checks...)
	r.OK = true
	for _, c := range r.Checks {
		if !c.OK {
			r.OK = false
		}
	}
}

var digestAlgorithms = []string{"sha256", "md5", "sha1", "crc32"}

func newDigest(algorithm string) hash.Hash {
	switch algorithm {
	case "sha256":
		return sha256.New()
	case "md5":
		// nosemgrep: go.lang.security.audit.crypto.use_of_weak_crypto.use-of-md5 -- only when the sender's control file (-marker) gives an md5 digest of the data file: an integrity check the sender chose, not a security control (artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
		return md5.New() // #nosec G401 -- only when the sender's control file (-marker) gives an md5 digest of the data file: an integrity check the sender chose, not authentication (see artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
	case "sha1":
		// nosemgrep: go.lang.security.audit.crypto.use_of_weak_crypto.use-of-sha1 -- only when the sender's control file (-marker) gives a sha1 digest of the data file: an integrity check the sender chose, not a security control (artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
		return sha1.New() // #nosec G401 -- only when the sender's control file (-marker) gives a sha1 digest of the data file: an integrity check the sender chose, not authentication (see artio-etl docs/adr/0004-deliveries-enforce-within-artios-boundary.md)
	case "crc32":
		return crc32.NewIEEE()
	}
	return nil
}

func readMarker(path string) (*Marker, error) {
	raw, err := os.ReadFile(path) // #nosec G304 -- path is -marker (default $ARTIO_ORCHESTRA_MARKER_FILE, the control file that released the run); parsed as JSON only
	if err != nil {
		return nil, fmt.Errorf("marker: %w", err)
	}
	var doc map[string]json.RawMessage
	if err := json.Unmarshal(raw, &doc); err != nil {
		return nil, fmt.Errorf("marker %s is not JSON: %w", path, err)
	}
	str := func(keys ...string) string {
		for _, k := range keys {
			var s string
			if v, ok := doc[k]; ok && json.Unmarshal(v, &s) == nil {
				if strings.TrimSpace(s) != "" {
					return strings.TrimSpace(s)
				}
			}
		}
		return ""
	}
	num := func(keys ...string) (*int64, error) {
		for _, k := range keys {
			v, ok := doc[k]
			if !ok {
				continue
			}
			var n json.Number
			if err := json.Unmarshal(v, &n); err != nil {
				var s string
				if json.Unmarshal(v, &s) != nil {
					return nil, fmt.Errorf("marker %s: %s is not a number", path, k)
				}
				n = json.Number(strings.TrimSpace(s))
			}
			i, err := strconv.ParseInt(n.String(), 10, 64)
			if err != nil {
				return nil, fmt.Errorf("marker %s: %s is not a whole number: %s", path, k, n)
			}
			return &i, nil
		}
		return nil, nil
	}
	m := &Marker{Path: path}
	if m.BusinessDate, err = contract.NormalizeBusinessDate(str("business_date", "effective_date", "as_of")); err != nil {
		return nil, fmt.Errorf("marker %s: %w", path, err)
	}
	if m.Records, err = num("records", "record_count"); err != nil {
		return nil, err
	}
	if m.Bytes, err = num("bytes", "size", "size_bytes"); err != nil {
		return nil, err
	}
	for _, alg := range digestAlgorithms {
		if d := str(alg); d != "" {
			if m.Digests == nil {
				m.Digests = map[string]string{}
			}
			m.Digests[alg] = normalizeDigest(alg, d)
		}
	}
	if sum := str("checksum", "hash", "digest"); sum != "" {
		alg := strings.ToLower(str("algorithm", "checksum_algorithm", "hash_algorithm"))
		alg = strings.ReplaceAll(strings.ReplaceAll(alg, "-", ""), "_", "")
		if alg == "" {
			return nil, fmt.Errorf("marker %s: checksum without an algorithm (sha256, md5, sha1, crc32)", path)
		}
		if newDigest(alg) == nil {
			return nil, fmt.Errorf("marker %s: checksum algorithm %q is not one of sha256, md5, sha1, crc32", path, alg)
		}
		if m.Digests == nil {
			m.Digests = map[string]string{}
		}
		m.Digests[alg] = normalizeDigest(alg, sum)
	}
	if df := str("data_file", "file"); df != "" {
		// A rooted name ("/x" or `\x` on Windows, which has no drive letter
		// and so is not IsAbs there) or one with a volume is taken as the
		// sender wrote it, for dataFileWithin to judge; only a plain
		// relative name is beside the control file.
		rooted := filepath.IsAbs(df) || filepath.VolumeName(df) != "" ||
			strings.HasPrefix(df, "/") || strings.HasPrefix(df, `\`)
		if !rooted {
			df = filepath.Join(filepath.Dir(path), df)
		}
		m.DataFile = df
	}
	return m, nil
}

// dataFileWithin refuses a data file the contract could not have read
// anyway. The control file is the sender's, so the name in it is kept to the
// feed: beside the control file, or the contract's own source (its pattern,
// or the path itself). An absolute path elsewhere, or one climbing out with
// .., is refused rather than ingested.
func (m *Marker) dataFileWithin(source string) error {
	if m.DataFile == "" {
		return nil
	}
	abs := func(p string) string {
		if a, err := filepath.Abs(p); err == nil {
			return a
		}
		return filepath.Clean(p)
	}
	df := abs(m.DataFile)
	if rel, err := filepath.Rel(abs(filepath.Dir(m.Path)), df); err == nil &&
		rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return nil
	}
	if source != "" {
		src := abs(source)
		if df == src {
			return nil
		}
		if ok, err := filepath.Match(src, df); err == nil && ok {
			return nil
		}
	}
	return fmt.Errorf("marker %s: data file %s is neither beside the control file nor matched by the contract's source %q",
		m.Path, m.DataFile, source)
}

func normalizeDigest(algorithm, value string) string {
	v := strings.ToLower(strings.TrimSpace(value))
	return strings.TrimPrefix(v, algorithm+":")
}

// promisesFile says whether the marker has anything to check the data
// file itself against.
func (m *Marker) promisesFile() bool {
	return m.Bytes != nil || len(m.Digests) > 0
}

// reconcileFile checks the data file's size and every digest the marker
// names, in one read, before decoding: a truncated or corrupted file is
// refused for what it is rather than decoded into plausible rubbish. Every
// check is returned; the error names the first that failed.
func (m *Marker) reconcileFile(path string) ([]Check, error) {
	if !m.promisesFile() {
		return nil, nil
	}
	f, err := os.Open(path) // #nosec G304 -- path is the run's landed file: -source-file, a match of the contract's source pattern, or a -marker data_file that dataFileWithin kept beside the control file or within the contract's source; read only
	if err != nil {
		return nil, err
	}
	defer f.Close()
	algorithms := make([]string, 0, len(m.Digests))
	for alg := range m.Digests {
		algorithms = append(algorithms, alg)
	}
	sort.Strings(algorithms)
	hashes := make([]hash.Hash, len(algorithms))
	writers := make([]io.Writer, 0, len(algorithms))
	for i, alg := range algorithms {
		hashes[i] = newDigest(alg)
		writers = append(writers, hashes[i])
	}
	var n int64
	if len(writers) > 0 {
		n, err = io.Copy(io.MultiWriter(writers...), f)
	} else {
		n, err = io.Copy(io.Discard, f)
	}
	if err != nil {
		return nil, err
	}
	var checks []Check
	if m.Bytes != nil {
		checks = append(checks, Check{Check: "bytes", Expected: strconv.FormatInt(*m.Bytes, 10), Actual: strconv.FormatInt(n, 10), OK: n == *m.Bytes})
	}
	for i, alg := range algorithms {
		got := hex.EncodeToString(hashes[i].Sum(nil))
		checks = append(checks, Check{Check: alg, Expected: m.Digests[alg], Actual: got, OK: got == m.Digests[alg]})
	}
	for _, c := range checks {
		if !c.OK {
			return checks, fmt.Errorf("marker %s says %s %s; %s is %s", filepath.Base(m.Path), c.Check, c.Expected, filepath.Base(path), c.Actual)
		}
	}
	return checks, nil
}

// reconcileRecords checks the extract's row count against the marker's.
// It applies to any source: a table load's marker can say how many rows
// the sending system changed that day.
func (m *Marker) reconcileRecords(rows int64) (*Check, error) {
	if m.Records == nil {
		return nil, nil
	}
	c := &Check{Check: "records", Expected: strconv.FormatInt(*m.Records, 10), Actual: strconv.FormatInt(rows, 10), OK: rows == *m.Records}
	if !c.OK {
		return c, fmt.Errorf("marker %s says %d records; the extract read %d", filepath.Base(m.Path), *m.Records, rows)
	}
	return c, nil
}

// verifyDigest and verifyRecords are the older names, kept for callers
// that only want the verdict.
func (m *Marker) verifyDigest(path string) error {
	_, err := m.reconcileFile(path)
	return err
}

func (m *Marker) verifyRecords(rows int64) error {
	_, err := m.reconcileRecords(rows)
	return err
}
