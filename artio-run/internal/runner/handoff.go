package runner

import (
	"os"
	"os/exec"
	"strconv"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// The data file a control file admitted is handed to artio-extract open.
//
// dataFileWithin checks it and pins its identity; artio-run then opens it
// again, finds the same file, and passes that open file to the extract: an
// inherited descriptor on Unix, an inherited handle on Windows, named by
// -data-fd. The extract reads only from it (artio-extract internal/datafile),
// so a file swapped in at the path during the extract, and swapped back
// before the check that follows it, is never read. The checks before and
// after the step stay: the one after still catches a change made to the
// pinned file itself.

// handoff is an open file passed to a child process.
type handoff struct {
	// value is the descriptor or handle number the child knows it by.
	value  uint64
	attach func(*exec.Cmd)
	close  func()
}

// extractReads says whether the contract's extract reads path as its data.
func extractReads(c *contract.Contract, path string) bool {
	switch c.Source.Kind {
	case "unload":
		return c.Source.Data == path
	case "files":
		return c.Source.Path == path
	}
	return false
}

// withDataFD gives the extract's subcommand -data-fd.
func withDataFD(argv []string, h *handoff) []string {
	if len(argv) == 0 {
		return argv
	}
	out := append([]string{argv[0], "-data-fd", strconv.FormatUint(h.value, 10)}, argv[1:]...)
	return out
}

// openForExtract opens the pinned data file for the extract, verified to be
// the file that was checked, and prepares to hand it over. It returns nil
// where the platform cannot hand a file over; the extract then opens the
// path, between the pin checks, as before.
func (m *Marker) openForExtract() (*os.File, *handoff, error) {
	f, err := m.open(m.resolved)
	if err != nil {
		return nil, nil, err
	}
	h, err := newHandoff(f)
	if err != nil || h == nil {
		f.Close()
		return nil, nil, err
	}
	return f, h, nil
}
