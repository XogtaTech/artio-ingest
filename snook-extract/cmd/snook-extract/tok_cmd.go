package main

import (
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"

	"github.com/XogtaTech/snook-tokstage"
)

// FPEKeyEnv names the environment variable holding the FF1 key, hex encoded.
//
// By reference and never in argv, exactly as the DSN is: argv is recorded in
// the run manifest and visible in a process list. §8.1 puts the key in the
// environment or OpenBao, on the source system, so the material that protects
// the data never travels with it.
const FPEKeyEnv = "SNOOK_FPE_KEY"

// addTokenizeFlag registers -tokenize: the contract's tokenization columns,
// verbatim JSON, so the declaration that was authored is the one applied.
func addTokenizeFlag(fs *flag.FlagSet) *string {
	return fs.String("tokenize", "",
		"contract tokenization columns as JSON; applied to values before they are written")
}

// buildStage returns the stage for this run, or nil when nothing is declared.
//
// dataset names the contract, which is what a `dataset`-scoped tweak is scoped
// to — so the same value tokenizes alike across every column of one pipeline
// and differently in another, unless the author asks for `shared`.
func buildStage(spec, dataset string) (*tokstage.Stage, error) {
	if strings.TrimSpace(spec) == "" {
		return nil, nil
	}
	var cols []tokstage.Column
	if err := json.Unmarshal([]byte(spec), &cols); err != nil {
		return nil, fmt.Errorf("-tokenize: %w", err)
	}
	if len(cols) == 0 {
		return nil, nil
	}

	var key []byte
	if raw := strings.TrimSpace(os.Getenv(FPEKeyEnv)); raw != "" {
		k, err := hex.DecodeString(raw)
		if err != nil {
			return nil, fmt.Errorf("%s is not hex: %w", FPEKeyEnv, err)
		}
		switch len(k) {
		case 16, 24, 32:
		default:
			return nil, fmt.Errorf(
				"%s decodes to %d bytes; AES needs 16, 24 or 32", FPEKeyEnv, len(k))
		}
		key = k
	}

	stage, err := tokstage.New(dataset, cols, key)
	if err != nil {
		// A stage that cannot be built is a run that must not happen: the
		// contract says these columns are protected, and proceeding would write
		// them in the clear under a document that claims otherwise.
		if key == nil {
			return nil, fmt.Errorf("%w (set %s to the FF1 key, hex encoded)", err, FPEKeyEnv)
		}
		return nil, err
	}
	if !stage.Any() {
		return nil, nil
	}
	return stage, nil
}

// tokenizerFor adapts the stage to the write path's interface, returning a
// genuinely nil interface when there is nothing to do — a typed nil pointer in
// a non-nil interface would make every `tok != nil` check in the writer true.
func tokenizerFor(s *tokstage.Stage) interface {
	Names() []string
	Protects(string) bool
	Apply(string, string) (string, error)
} {
	if s == nil {
		return nil
	}
	return s
}
