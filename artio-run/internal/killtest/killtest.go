// Package killtest ends a run at each of its steps, for the tests of both
// kinds of run: the test starts itself again as the run, and the run and the
// programs it starts write down each step they come to. The first process
// that writes line N ends the run with SIGKILL, for each N in turn.
package killtest

import (
	"bytes"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-run/internal/runstate"
)

const (
	stepsEnv = "ARTIO_KILLTEST_STEPS"
	atEnv    = "ARTIO_KILLTEST_AT"
)

// Tool is a shell script that does the work of the program command, writes the
// step down as "tool <name> <arguments>", and ends the run that started it if
// its turn has come: the work is done by then, and the run never hears of it.
func Tool(name, command string) string {
	return "#!/bin/sh\n" + command + "\nrc=$?\n" +
		"echo \"tool " + name + " $*\" >> \"$" + stepsEnv + "\"\n" +
		"[ \"$(wc -l < \"$" + stepsEnv + "\")\" -eq \"$" + atEnv + "\" ] && kill -9 $PPID\n" +
		"exit $rc\n"
}

// Child says whether this process is the run of a kill test.
func Child() bool { return os.Getenv(atEnv) != "" }

// Step writes a step of the run down, and ends the run if its turn has come.
func Step(what string) {
	path := os.Getenv(stepsEnv)
	f, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600) // #nosec G304 G703 -- test support, in no binary: the steps file EachStep made in t.TempDir
	if err != nil {
		panic(err)
	}
	if _, err := f.WriteString(what + "\n"); err != nil {
		panic(err)
	}
	f.Close()
	b, err := os.ReadFile(path) // #nosec G304 G703 -- as above
	if err != nil {
		panic(err)
	}
	if strconv.Itoa(bytes.Count(b, []byte("\n"))) == os.Getenv(atEnv) {
		p, _ := os.FindProcess(os.Getpid())
		_ = p.Kill()
		select {}
	}
}

// Save and InDoubt are runstate's, with a step before and after each write.
func Save(runDir string, s *runstate.RunState) error {
	Step("before the state " + s.Data)
	err := runstate.Save(runDir, s)
	Step("state " + s.Data)
	return err
}

func InDoubt(runDir string, s runstate.RunState) error {
	Step("before the state " + runstate.DataIncomplete)
	err := runstate.InDoubt(runDir, s)
	Step("state " + runstate.DataIncomplete)
	return err
}

// Killed is a run that was ended after Steps, the last of them included.
type Killed struct {
	Steps []string
	Runs  string // the directory the run directories are in
}

// EachStep runs the test named test again as a run, ended at its first step,
// at its second, and so on until one comes to its end. prepare makes what a
// run needs, new each time, and returns the environment it is given and where
// its run directories will be.
func EachStep(t *testing.T, test string, prepare func(t *testing.T) (env []string, runs string), check func(t *testing.T, k Killed)) {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("the programs a run starts are shell scripts here")
	}
	for n := 1; ; n++ {
		if n > 100 {
			t.Fatal("the run never comes to its end")
		}
		ended := false
		t.Run("step "+strconv.Itoa(n), func(t *testing.T) {
			// Under the race detector each of the many processes would wait a
			// second before it ends.
			t.Setenv("GORACE", "atexit_sleep_ms=0")
			env, runs := prepare(t)
			steps := filepath.Join(t.TempDir(), "steps")
			// nosemgrep: go.lang.security.audit.dangerous-exec-command.dangerous-exec-command -- test support, in no binary: re-executes this test binary (os.Args[0]) as the run
			cmd := exec.Command(os.Args[0], "-test.run=^"+test+"$") // #nosec G204 G702 -- test support, in no binary: this test itself, by a name the test gives
			cmd.Env = append(append(os.Environ(), env...), stepsEnv+"="+steps, atEnv+"="+strconv.Itoa(n))
			out, err := cmd.CombinedOutput()
			b, _ := os.ReadFile(steps) // #nosec G304 -- the test's own file
			lines := strings.Split(strings.TrimSpace(string(b)), "\n")
			var exit *exec.ExitError
			if err == nil {
				ended = true
				if n < 4 || len(lines) >= n {
					t.Fatalf("the run was not ended at step %d of %d:\n%s", n, len(lines), out)
				}
				return
			}
			if !errors.As(err, &exit) || exit.Exited() {
				ended = true
				t.Fatalf("the run failed by itself: %v\n%s", err, out)
			}
			check(t, Killed{Steps: lines, Runs: runs})
		})
		if ended {
			return
		}
	}
}

// Check looks at the one record of the run that was ended. sent says whether a
// step sent rows of this run; touched whether one wrote at a destination at all.
func (k Killed) Check(t *testing.T, sent, touched func(step string) bool) {
	t.Helper()
	dirs, _ := filepath.Glob(filepath.Join(k.Runs, "*"))
	if len(dirs) == 0 {
		t.Fatalf("no run directory; steps:\n%s", strings.Join(k.Steps, "\n"))
	}
	st, err := runstate.Load(dirs[len(dirs)-1])
	if len(k.Steps) == 1 {
		if err == nil {
			t.Fatal("there is a record before the first one is written")
		}
		return
	}
	if err != nil {
		t.Fatalf("no record: %v", err)
	}
	any, own, doubt := false, false, false
	for _, s := range k.Steps {
		own = own || sent(s)
		any = any || touched(s)
		doubt = doubt || s == "state "+runstate.DataIncomplete
	}
	last := k.Steps[len(k.Steps)-1]
	switch {
	case (own || touched(last)) && !st.RowsMustNotBeResent:
		t.Fatalf("rows may be at a destination, and the record says %q; steps:\n%s", st.Data, strings.Join(k.Steps, "\n"))
	case !any && !doubt && (st.Data != runstate.DataNotCommitted || st.RowsMustNotBeResent):
		t.Fatalf("nothing was sent, and the record says %q; steps:\n%s", st.Data, strings.Join(k.Steps, "\n"))
	}
}
