//go:build unix

package runner

import (
	"os"
	"os/exec"
)

// newHandoff passes f as the child's first extra descriptor, 3.
func newHandoff(f *os.File) (*handoff, error) {
	return &handoff{
		value:  3,
		attach: func(cmd *exec.Cmd) { cmd.ExtraFiles = []*os.File{f} },
		close:  func() {},
	}, nil
}
