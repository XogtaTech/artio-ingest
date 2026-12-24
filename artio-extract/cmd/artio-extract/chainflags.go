package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"strings"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

// runChain is artio-run's statement about the run before this one, the
// -run-chain flag's JSON.
type runChain struct {
	Status         string `json:"status"`
	Reason         string `json:"reason,omitempty"`
	PrevRun        string `json:"prev_run,omitempty"`
	ExpectedSHA256 string `json:"expected_sha256,omitempty"`
	FoundSHA256    string `json:"found_sha256,omitempty"`
}

// addChainFlags adds the flags every extracting subcommand takes to link its
// manifest to the one before. The returned function is called once, after
// parsing and before anything is read: a previous manifest that is not there,
// or is not the one artio-run checked, stops the run while that costs nothing.
func addChainFlags(fs *flag.FlagSet) func() (manifest.Link, error) {
	prev := fs.String("prev-manifest", "", "previous manifest (hash chain)")
	run := fs.String("run-chain", "",
		"set by artio-run: JSON saying whether this run is the first, linked to the one\n"+
			"-prev-manifest names, or a recorded break in the chain, and why")
	return func() (manifest.Link, error) { return chainLink(*prev, *run) }
}

func chainLink(prev, run string) (manifest.Link, error) {
	var link manifest.Link
	if prev != "" {
		digest, _, err := manifest.FileSHA256(prev)
		if err != nil {
			return link, fmt.Errorf("read prev manifest: %w", err)
		}
		link.PrevManifestSHA256 = digest
	}
	if run == "" {
		return link, nil
	}
	var rc runChain
	dec := json.NewDecoder(strings.NewReader(run))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&rc); err != nil {
		return link, fmt.Errorf("-run-chain: %w", err)
	}
	link.Status, link.PrevRun = rc.Status, rc.PrevRun
	switch rc.Status {
	case manifest.ChainLinked:
		if prev == "" || rc.ExpectedSHA256 == "" {
			return link, fmt.Errorf("-run-chain: status linked needs -prev-manifest and expected_sha256")
		}
		if link.PrevManifestSHA256 != rc.ExpectedSHA256 {
			return link, fmt.Errorf("previous manifest %s changed after artio-run checked it: "+
				"%s, expected %s", prev, link.PrevManifestSHA256, rc.ExpectedSHA256)
		}
	case manifest.ChainFirst, manifest.ChainBreak:
		if prev != "" {
			return link, fmt.Errorf("-run-chain: status %s does not take -prev-manifest", rc.Status)
		}
		if rc.Status == manifest.ChainBreak && rc.Reason == "" {
			return link, fmt.Errorf("-run-chain: status break needs a reason")
		}
		link.Reason = rc.Reason
		link.ExpectedPrevSHA256, link.FoundPrevSHA256 = rc.ExpectedSHA256, rc.FoundSHA256
	default:
		return link, fmt.Errorf("-run-chain: status %q is not first, linked or break", rc.Status)
	}
	return link, nil
}
