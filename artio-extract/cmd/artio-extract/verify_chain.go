// artio-extract verify -chain: the whole sequence, not one link of it.
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/manifest"
)

// chainEntry is one run's manifest, or the lack of one.
type chainEntry struct {
	name   string // the run directory's name, or the manifest's path
	path   string
	m      *manifest.Manifest
	raw    []byte
	digest string

	// From run.json, when the entry is a run directory.
	succeeded, extracted bool
	recorded             string // the digest run.json has for the manifest
	started, completed   time.Time
}

// chainReport prints as it goes and counts what failed. A note is something
// the reader has to know and that is not a failure.
type chainReport struct{ failures, notes int }

func (r *chainReport) ok(name, detail string) { fmt.Printf("  ok    %s: %s\n", name, detail) }
func (r *chainReport) note(name, detail string) {
	r.notes++
	fmt.Printf("  note  %s: %s\n", name, detail)
}
func (r *chainReport) fail(name, detail string) {
	r.failures++
	fmt.Printf("  FAIL  %s: %s\n", name, detail)
}

func runVerifyChain(args []string) int {
	r := &chainReport{}
	var verified int
	var err error
	if info, serr := os.Stat(args[0]); serr == nil && info.IsDir() {
		if len(args) > 1 {
			fmt.Fprintln(os.Stderr, "verify -chain takes one state directory, or manifests; not both")
			return 2
		}
		verified, err = verifyStateDir(r, args[0])
	} else {
		verified, err = verifyListed(r, args)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "verify -chain:", err)
		return 1
	}
	if r.failures > 0 {
		fmt.Printf("verify: %d FAILURE(S) in a chain of %d manifest(s)\n", r.failures, verified)
		return 1
	}
	fmt.Printf("verify: %d manifest(s), every link between them verified, %d note(s)\n", verified, r.notes)
	return 0
}

func statusText(m *manifest.Manifest) string {
	switch {
	case m.Chain.Status == manifest.ChainBreak:
		s := "break: " + m.Chain.BreakReason
		if m.Chain.PrevRun != "" {
			s += ", after run " + m.Chain.PrevRun
		}
		return s
	case m.Chain.Status != "":
		return m.Chain.Status
	case m.Chain.PrevManifestSHA256 != "":
		return manifest.ChainLinked
	}
	return "unlinked"
}

// load reads the entry's manifest. A missing file is left for the caller,
// which knows whether the run should have one.
func (e *chainEntry) load() error {
	raw, err := os.ReadFile(e.path) // #nosec G304 -- a manifest named on the command line, or <state directory>/runs/<run>/extract.manifest.json; read-only
	if err != nil {
		return err
	}
	e.raw, e.digest = raw, manifest.BytesSHA256(raw)
	var m manifest.Manifest
	if err := json.Unmarshal(raw, &m); err != nil {
		return fmt.Errorf("parse: %w", err)
	}
	e.m = &m
	return nil
}

// selfCheck is whether the manifest is the one its run wrote.
func (e *chainEntry) selfCheck() string {
	claimed, self, err := manifest.SelfHash(e.raw)
	switch {
	case err != nil:
		return err.Error()
	case claimed != self:
		return fmt.Sprintf("manifest edited: its self hash is %s and it records %s", self, claimed)
	case e.recorded != "" && e.recorded != e.digest:
		return fmt.Sprintf("manifest altered: its digest is %s and its run.json records %s", e.digest, e.recorded)
	}
	return ""
}

// verifyListed checks manifests given oldest first: each links to the one
// before it. The first may link to one that was not given; that is where the
// sequence starts, and it is said.
func verifyListed(r *chainReport, paths []string) (int, error) {
	var prev *chainEntry
	for _, p := range paths {
		e := &chainEntry{name: p, path: p}
		if err := e.load(); err != nil {
			r.fail(p, err.Error())
			prev = e
			continue
		}
		if bad := e.selfCheck(); bad != "" {
			r.fail(p, bad)
		}
		switch {
		case prev == nil:
			r.note(p, "the sequence starts here ("+statusText(e.m)+"); nothing before it was checked")
		case prev.digest != "" && e.m.Chain.PrevManifestSHA256 == prev.digest:
			r.ok(p, "linked to "+prev.name)
		default:
			r.fail(p, "not linked to "+prev.name+" ("+statusText(e.m)+")")
		}
		prev = e
	}
	return len(paths), nil
}

// verifyStateDir checks every run artio-run keeps for one contract.
//
// The chain is the manifests of the runs that succeeded, and of any failed run
// a later one linked to: its batch was delivered by the replay that later run
// began with. The manifest of any other failed run is not in it.
func verifyStateDir(r *chainReport, dir string) (int, error) {
	entries, err := stateEntries(dir)
	if err != nil {
		return 0, err
	}
	if len(entries) == 0 {
		return 0, fmt.Errorf("%s holds no runs; name the directory of one contract, <state>/<contract>", dir)
	}
	latest, latestErr := latestRun(dir)

	byDigest := map[string]*chainEntry{}
	for _, e := range entries {
		if e.digest != "" {
			byDigest[e.digest] = e
		}
	}
	member := map[*chainEntry]bool{}
	var add func(e *chainEntry)
	add = func(e *chainEntry) {
		if member[e] {
			return
		}
		member[e] = true
		if e.m != nil {
			if prev := byDigest[e.m.Chain.PrevManifestSHA256]; prev != nil {
				add(prev)
			}
		}
	}
	latestThere := false
	for _, e := range entries {
		if e.succeeded && (e.extracted || e.m != nil) {
			add(e)
		}
		if e.name == latest {
			latestThere = true
			if e.m != nil {
				add(e) // run.json may not have been written; the checkpoint was
			}
		}
	}

	// What `latest` says, because the newest manifest has no later one to
	// vouch for it: a newest run deleted whole shows only here.
	switch {
	case latestErr != nil && len(member) > 0:
		r.fail("latest", latestErr.Error())
	case latestErr == nil && !latestThere:
		r.fail("latest", "names run "+latest+", which is not here")
	}

	var chain []*chainEntry
	outside := 0
	for _, e := range entries {
		if member[e] {
			chain = append(chain, e)
		} else if e.raw != nil {
			outside++
		}
	}
	if len(chain) == 0 {
		return 0, fmt.Errorf("no run in %s extracted and succeeded; there is no chain to verify", dir)
	}
	started, unlinked := false, 0
	successors := map[string][]*chainEntry{}
	for i, e := range chain {
		if e.m == nil {
			detail := "the run extracted and its manifest is missing"
			if e.raw != nil {
				detail = "the manifest cannot be parsed"
			}
			r.fail(e.name, detail)
			started = true
			continue
		}
		if bad := e.selfCheck(); bad != "" {
			r.fail(e.name, bad)
		}
		link := e.m.Chain
		switch {
		case link.PrevManifestSHA256 != "":
			successors[link.PrevManifestSHA256] = append(successors[link.PrevManifestSHA256], e)
			prev := byDigest[link.PrevManifestSHA256]
			switch {
			case prev != nil:
				r.ok(e.name, "linked to "+prev.name)
			case link.PrevRun != "" && link.PrevRun < entries[0].name:
				// Older than anything kept: removed by retention, or by
				// somebody. The two look the same from here.
				r.note(e.name, "linked to run "+link.PrevRun+", older than every run here; nothing before this one was checked")
			default:
				r.fail(e.name, "linked to run "+orUnknown(link.PrevRun)+", whose manifest "+
					link.PrevManifestSHA256+" is missing or was altered")
			}
			started = true
		case link.Status == manifest.ChainFirst:
			// Two first runs that overlapped could not have seen each other.
			var before *chainEntry
			for _, p := range chain[:i] {
				if p.completed.IsZero() || e.started.IsZero() || p.completed.Before(e.started) {
					before = p
				}
			}
			if before != nil {
				r.fail(e.name, "says it is the first run, and run "+before.name+" finished before it started")
			} else {
				r.ok(e.name, "the first run in this state directory")
			}
			started = true
		case link.Status == manifest.ChainBreak:
			if i == 0 {
				r.note(e.name, "the chain starts here at a recorded "+statusText(e.m))
			} else {
				r.fail(e.name, "recorded chain "+statusText(e.m))
			}
			started = true
		case started:
			r.fail(e.name, "records no link, after runs that do")
		default:
			unlinked++
		}
	}
	if unlinked > 0 {
		r.note(chain[0].name, fmt.Sprintf("%d run(s) from here on record no link: written before artio-run linked manifests", unlinked))
	}
	for _, e := range chain {
		if next := successors[e.digest]; e.digest != "" && len(next) > 1 {
			names := make([]string, len(next))
			for i, n := range next {
				names[i] = n.name
			}
			r.note(e.name, "fork: runs "+strings.Join(names, " and ")+" all link to it, as runs that "+
				"overlapped do; later runs link on from one of them only")
		}
	}
	if outside > 0 {
		r.note(dir, fmt.Sprintf("%d manifest(s) of runs that did not succeed are not in the chain", outside))
	}
	return len(chain), nil
}

func orUnknown(run string) string {
	if run == "" {
		return "(unnamed)"
	}
	return run
}

// stateEntries reads <dir>/runs, oldest first.
func stateEntries(dir string) ([]*chainEntry, error) {
	list, err := os.ReadDir(filepath.Join(dir, "runs"))
	if err != nil {
		return nil, err
	}
	var out []*chainEntry
	for _, d := range list {
		if !d.IsDir() {
			continue
		}
		runDir := filepath.Join(dir, "runs", d.Name())
		e := &chainEntry{name: d.Name(), path: filepath.Join(runDir, "extract.manifest.json")}
		if err := e.readRun(filepath.Join(runDir, "run.json")); err != nil {
			return nil, err
		}
		// A manifest that is missing or does not parse leaves e.m nil, which
		// is reported when the run turns out to belong to the chain.
		if err := e.load(); err != nil && !errors.Is(err, fs.ErrNotExist) && e.raw == nil {
			return nil, err
		}
		out = append(out, e)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].name < out[j].name })
	return out, nil
}

// readRun takes from run.json what the chain needs. A run with none never
// finished; one that cannot be parsed is an error, because whether the run
// belongs to the chain can then not be told.
func (e *chainEntry) readRun(path string) error {
	raw, err := os.ReadFile(path) // #nosec G304 -- <the state directory named on the command line>/runs/<run>/run.json; read-only
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	var run struct {
		Outcome     string `json:"outcome"`
		StartedAt   string `json:"started_at"`
		CompletedAt string `json:"completed_at"`
		Steps       []struct {
			Name     string `json:"name"`
			Manifest string `json:"manifest_sha256"`
		} `json:"steps"`
	}
	if err := json.Unmarshal(raw, &run); err != nil {
		return fmt.Errorf("%s is damaged: %w", path, err)
	}
	e.succeeded = run.Outcome == "succeeded"
	e.started, _ = time.Parse(time.RFC3339Nano, run.StartedAt)
	e.completed, _ = time.Parse(time.RFC3339Nano, run.CompletedAt)
	for _, s := range run.Steps {
		if s.Name == "extract" {
			e.extracted, e.recorded = true, s.Manifest
		}
	}
	return nil
}

// latestRun is the run artio-run's `latest` names: a symlink to runs/<run>,
// or a file holding that path where symlinks are unavailable.
func latestRun(dir string) (string, error) {
	link := filepath.Join(dir, "latest")
	target, err := os.Readlink(link)
	if err != nil {
		raw, rerr := os.ReadFile(link) // #nosec G304 -- <the state directory named on the command line>/latest; read-only
		if rerr != nil {
			return "", fmt.Errorf("the checkpoint cannot be read: %w", rerr)
		}
		target = strings.TrimSpace(string(raw))
	}
	clean := filepath.Clean(target)
	if filepath.Dir(clean) != "runs" {
		return "", fmt.Errorf("the checkpoint names %q, not a run", target)
	}
	return filepath.Base(clean), nil
}
