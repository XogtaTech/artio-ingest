package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"runtime/debug"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/xogtatech/artio-ingest/artio-tokstage"
	"github.com/xogtatech/gomainframe/copybook"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
	"github.com/xogtatech/artio-ingest/artio-extract/internal/pipeline"
)

// runPremint is the first pass of a two-pass unload: it mints every key the
// unload will need, before the unload runs.
//
// It reads only the columns a vault mints for (a vault-token column, an
// encrypt column's subject) and dedupes them in memory. It then sends them
// through the same tokenize stage the unload uses, in windows of -vault-window,
// discarding what comes back. The unload that follows finds every key already
// there and only resolves.
//
// What it saves is commits, not bytes. Inside the unload each request carries
// one batch's new values, a few hundred per vault partition, and every commit
// waits on the synchronous standby while the decode waits on the commit. Here
// a request carries a full window of values nobody has seen, and nothing waits
// on it but the next window.
//
// The values never touch disk. The decode's output is written to a scratch
// directory with the collected columns nulled, and removed on the way out.
func runPremint(args []string) int {
	fs := flag.NewFlagSet("premint", flag.ExitOnError)
	copybookPath := fs.String("copybook", "", "COBOL copybook path")
	data := fs.String("data", "", "UNLOAD dataset path")
	codePage := fs.String("code-page", "cp037", "EBCDIC code page")
	encoding := fs.String("encoding", "ebcdic", "ebcdic or ascii")
	asciiCharset := fs.String("ascii-charset", "ascii", "for -encoding ascii: ascii, latin1 or windows-1252")
	recordFormat := fs.String("record-format", "fixed", "fixed, rdw or bdw")
	table := fs.String("table", "", "table label; the dataset the vaults record the keys against, as the unload will")
	decodeWorkers := fs.Int("decode-workers", 0, "decode this many record ranges at the same time")
	batchRows := fs.Int("batch-rows", 0, "records decoded per batch (0 uses the default of 8192)")
	chunk := fs.Int("chunk", 1_000_000,
		"distinct values handed to the stage per call; the client splits each into\n\t\t-vault-window requests and runs -custody-concurrency / -keyring-concurrency of them at once")
	sortKeys := fs.Bool("sort", false,
		"mint in sorted order rather than hash order. A vault indexed on the value\n\t\t(keyring's subject_id) then inserts next to its last insert instead of on\n\t\ta random page, which keeps the pages a checkpoint must write few")
	scratch := fs.String("scratch", "", "directory for the throwaway decode output (default: the system temp directory)")
	tokSpec := addTokenizeFlag(fs)
	tokWorkers := addTokenizeWorkersFlag(fs)
	vaultConc := addVaultConcurrencyFlag(fs)
	keyringConc := addKeyringConcurrencyFlag(fs)
	vaultWindow := addVaultWindowFlag(fs)
	_ = fs.Parse(args)

	if *copybookPath == "" || *data == "" || strings.TrimSpace(*tokSpec) == "" {
		fmt.Fprintln(os.Stderr, "premint requires -copybook, -data and -tokenize")
		return 2
	}
	if *chunk < 1 {
		fmt.Fprintln(os.Stderr, "-chunk must be at least 1")
		return 2
	}

	var cols []tokstage.Column
	if err := json.Unmarshal([]byte(*tokSpec), &cols); err != nil {
		fmt.Fprintf(os.Stderr, "-tokenize: %v\n", err)
		return 2
	}
	// What each vault mints for. A vault-token column is keyed on its own
	// values; an encrypt column on its subject's.
	var tokenCols, encCols []tokstage.Column
	var collect []string
	for _, c := range cols {
		switch c.Mode {
		case tokstage.ModeVaultToken:
			tokenCols = append(tokenCols, c)
			collect = append(collect, c.Name)
		case tokstage.ModeEncrypt:
			encCols = append(encCols, c)
			collect = append(collect, c.SubjectColumn)
		}
	}
	if len(collect) == 0 {
		fmt.Fprintln(os.Stderr, "premint: -tokenize declares no vault-token or encrypt column; nothing to mint")
		return 2
	}

	schemaText, err := os.ReadFile(*copybookPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "read copybook: %v\n", err)
		return 1
	}
	root, err := copybook.Parse(string(schemaText))
	if err != nil {
		fmt.Fprintf(os.Stderr, "parse copybook: %v\n", err)
		return 1
	}
	// Every column but the collected ones is dropped, so it is never decoded.
	var drop []string
	found := map[string]bool{}
	for _, f := range manifest.FieldsFromNode(root) {
		keep := false
		for _, c := range collect {
			if strings.EqualFold(f.Name, c) {
				keep, found[strings.ToUpper(c)] = true, true
			}
		}
		if !keep {
			drop = append(drop, f.Name)
		}
	}
	for _, c := range collect {
		if !found[strings.ToUpper(c)] {
			fmt.Fprintf(os.Stderr, "premint: column %q is not in the copybook\n", c)
			return 2
		}
	}

	cfg, err := cfgFor(*codePage, *encoding, *asciiCharset, *recordFormat)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	if *batchRows > 0 {
		cfg.BatchSize = *batchRows
	}
	if err := checkFraming(*data, cfg, false); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}

	// Budgeted exactly as the unload budgets them. Left at the library default
	// of 2, the keyring paced minting at 15.9k/s on a 98%-idle box.
	stage, err := buildStage(*tokSpec, *table, *tokWorkers,
		vaultBudget(*vaultConc, *decodeWorkers),
		keyringBudget(*keyringConc, *decodeWorkers), *vaultWindow)
	if err != nil {
		fmt.Fprintf(os.Stderr, "tokenize: %v\n", err)
		return 2
	}
	if stage == nil {
		fmt.Fprintln(os.Stderr, "premint: the tokenize stage is empty")
		return 2
	}

	dir, err := os.MkdirTemp(*scratch, "premint-")
	if err != nil {
		fmt.Fprintf(os.Stderr, "scratch: %v\n", err)
		return 1
	}
	defer os.RemoveAll(dir)

	// Pass one: read the keys.
	keys := pipeline.NewKeyCollector(collect)
	cfg.Transform = asTransform([]pipeline.Transform{keys})
	cfg.Drop = drop
	began := time.Now()
	rows, _, _, err := decodeTo([]string{dir + "/keys.parquet"}, *data, schemaText,
		true, 0, "", *decodeWorkers, cfg)
	if err != nil {
		fmt.Fprintf(os.Stderr, "convert: %v\n", err)
		return 1
	}
	scanned := time.Since(began)
	_ = os.RemoveAll(dir)
	fmt.Fprintf(os.Stderr, "premint: read %d rows in %.1fs\n", rows, scanned.Seconds())

	// Pass one, second half: mint. The two vaults are different services and
	// run side by side, each at its own concurrency.
	type result struct {
		Column   string  `json:"column"`
		Vault    string  `json:"vault"`
		Distinct int     `json:"distinct"`
		Seconds  float64 `json:"seconds"`
		PerSec   float64 `json:"per_second"`
		Error    string  `json:"error,omitempty"`
	}
	ctx := context.Background()
	var wg sync.WaitGroup
	results := make([]result, len(tokenCols)+len(encCols))
	mint := func(slot int, col, vault string, values []string, call func([]string) error) {
		defer wg.Done()
		r := result{Column: col, Vault: vault, Distinct: len(values)}
		if *sortKeys {
			sort.Strings(values)
		}
		start := time.Now()
		for lo := 0; lo < len(values); lo += *chunk {
			hi := min(lo+*chunk, len(values))
			if err := call(values[lo:hi]); err != nil {
				r.Error = err.Error()
				break
			}
			// Minted; let the strings go, so the process shrinks as it works.
			clear(values[lo:hi])
			el := time.Since(start).Seconds()
			fmt.Fprintf(os.Stderr, "premint: %s %s %d/%d (%.0f/s)\n",
				vault, col, hi, len(values), float64(hi)/el)
		}
		r.Seconds = time.Since(start).Seconds()
		if r.Seconds > 0 {
			r.PerSec = float64(r.Distinct) / r.Seconds
		}
		results[slot] = r
	}
	// Taken before the mint starts, so the sets are gone before the slices
	// that replace them start to shrink. A column that is both a vault-token
	// column and a subject column is one set, taken once.
	taken := map[string][]string{}
	take := func(col string) []string {
		u := strings.ToUpper(col)
		if v, ok := taken[u]; ok {
			return v
		}
		taken[u] = keys.Take(col)
		return taken[u]
	}
	for _, c := range tokenCols {
		take(c.Name)
	}
	for _, c := range encCols {
		take(c.SubjectColumn)
	}
	// The sets are gone; hand their memory back rather than waiting for the
	// scavenger, since the vaults on this machine want it now.
	debug.FreeOSMemory()

	slot := 0
	for _, c := range tokenCols {
		name := c.Name
		wg.Add(1)
		go mint(slot, name, "custody", take(name), func(v []string) error {
			_, err := stage.ApplyColumnCtx(ctx, name, v, nil)
			return err
		})
		slot++
	}
	for _, c := range encCols {
		name := c.Name
		wg.Add(1)
		go mint(slot, name, "keyring", take(c.SubjectColumn), func(subjects []string) error {
			// The value is a placeholder: the request is for the key, and the
			// ciphertext is discarded.
			placeholder := make([]string, len(subjects))
			for i := range placeholder {
				placeholder[i] = "0"
			}
			_, err := stage.ApplyColumnWithSubjects(ctx, name, placeholder, nil, subjects)
			return err
		})
		slot++
	}
	wg.Wait()

	summary := struct {
		Rows        int64          `json:"rows_read"`
		ReadSeconds float64        `json:"read_seconds"`
		Total       float64        `json:"total_seconds"`
		Columns     []result       `json:"columns"`
		Stage       tokstage.Stats `json:"stage"`
	}{int64(rows), scanned.Seconds(), time.Since(began).Seconds(), results, stage.Stats()}
	out, _ := json.MarshalIndent(summary, "", "  ")
	fmt.Println(string(out))
	for _, r := range results {
		if r.Error != "" {
			return 1
		}
	}
	return 0
}
