package runner

import (
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/contract"
)

// fakeExtractRead is the fake artio-extract's read of its data file: from
// the handed-over descriptor or handle when -data-fd is given, after
// swapping another file in at the path when asked to (and back after).
func fakeExtractRead(t *testing.T, args []string, out string) {
	read := "no -data-fd"
	if fd := flagValue(args, "-data-fd"); fd != "" {
		path := flagValue(args, "-data")
		aside := path + ".aside"
		swapped := false
		if os.Getenv("TEST_EXTRACT_SWAP_DATA") != "" {
			if err := os.Rename(path, aside); err == nil {
				swapped = os.WriteFile(path, []byte("SWAPPED-IN"), 0o600) == nil
			}
		}
		read = readHandedOver(t, fd, path)
		if swapped {
			_ = os.Remove(path)
			_ = os.Rename(aside, path)
		}
	}
	if err := os.WriteFile(out, []byte(read), 0o600); err != nil {
		t.Fatal(err)
	}
}

func readHandedOver(t *testing.T, fd, path string) string {
	n, err := strconv.ParseUint(fd, 10, 64)
	if err != nil {
		t.Fatal(err)
	}
	f := os.NewFile(uintptr(n), path)
	if f == nil {
		return "bad -data-fd"
	}
	b, err := io.ReadAll(io.NewSectionReader(f, 0, 1<<20))
	if err != nil {
		return "read failed: " + err.Error()
	}
	return string(b)
}

// TestHandoffChild is the child of TestTheDataFileIsHandedOverOpen.
func TestHandoffChild(t *testing.T) {
	fd := os.Getenv("TEST_HANDOFF_FD")
	if fd == "" {
		return
	}
	os.Stdout.WriteString("read:" + readHandedOver(t, fd, os.Getenv("TEST_HANDOFF_PATH")))
}

// The open file reaches the child as the descriptor (Unix) or handle
// (Windows) -data-fd names, and the child reads the file that was opened,
// whatever is at the path by then.
func TestTheDataFileIsHandedOverOpen(t *testing.T) {
	if os.Getenv("TEST_HANDOFF_FD") != "" {
		return
	}
	dir := t.TempDir()
	path := filepath.Join(dir, "card_txn.dat")
	writeFile(t, path, "PINNED-ROWS")
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	h, err := newHandoff(f)
	if err != nil {
		t.Fatal(err)
	}
	if h == nil {
		t.Skip("this platform cannot hand an open file to a child")
	}
	defer h.close()
	// Swapped at the path after it was opened. Windows will not replace a
	// file a handle has open, which protects it the same way.
	evil := filepath.Join(dir, "evil.dat")
	writeFile(t, evil, "SWAPPED-IN")
	if err := os.Rename(evil, path); err != nil && runtime.GOOS != "windows" {
		t.Fatal(err)
	}
	// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- _test.go only: re-executes this test binary (os.Args[0]) as the child that inherits the handed-over file
	cmd := exec.Command(os.Args[0], "-test.run=^TestHandoffChild$")
	cmd.Env = append(os.Environ(),
		"TEST_HANDOFF_FD="+strconv.FormatUint(h.value, 10), "TEST_HANDOFF_PATH="+path)
	h.attach(cmd)
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("child: %v", err)
	}
	if !strings.Contains(string(out), "read:PINNED-ROWS") {
		t.Fatalf("the child read %q", out)
	}
}

// End to end: a control file admits its data file; artio-extract is handed
// that file open (-data-fd) and reads it, even with another file swapped in
// at the path, and back, while it runs. Before, the extract opened the path,
// and a swap-and-restore between the pin checks went unread by them.
func TestTheExtractReadsThePinnedFileNotThePath(t *testing.T) {
	needsShell(t)
	tempDir := t.TempDir()
	binDir := filepath.Join(tempDir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	installFakeTools(t, binDir)
	landing := filepath.Join(tempDir, "landing")
	data := filepath.Join(landing, "card_txn_2026-09-04.dat")
	writeFile(t, data, "PINNED-ROWS")
	ctl := filepath.Join(landing, "card_txn_2026-09-04.ctl")
	writeFile(t, ctl, `{"data_file":"card_txn_2026-09-04.dat"}`)

	c := testContract(contract.FlowDirectIngest, filepath.Join(landing, "card_txn_*.dat"))
	contractPath := filepath.Join(tempDir, "contract.yaml")
	writeFile(t, contractPath, "contract: 1\n")
	t.Setenv("TEST_PARQ_BINARY", os.Args[0])
	t.Setenv("TEST_PARQ_FINGERPRINT", c.Fingerprint())
	readOut := filepath.Join(tempDir, "read")
	t.Setenv("TEST_EXTRACT_DATA_OUT", readOut)
	t.Setenv("TEST_EXTRACT_SWAP_DATA", "1")

	runErr := Run(c, contractPath, Options{StateDir: filepath.Join(tempDir, "state"), BinDir: binDir, MarkerPath: ctl})
	got, err := os.ReadFile(readOut)
	if err != nil {
		t.Fatalf("the extract did not run (run: %v): %v", runErr, err)
	}
	if string(got) != "PINNED-ROWS" {
		t.Fatalf("the extract read %q (run: %v); want the pinned file", got, runErr)
	}
}
