//go:build windows

package runner

import (
	"fmt"
	"os"
	"os/exec"
	"syscall"
)

// newHandoff makes an inheritable duplicate of f's handle and lets the child
// inherit exactly that handle; an inherited handle has the same value in the
// child, which is what -data-fd tells it.
func newHandoff(f *os.File) (*handoff, error) {
	self, err := syscall.GetCurrentProcess()
	if err != nil {
		return nil, fmt.Errorf("hand the data file to artio-extract: %w", err)
	}
	var dup syscall.Handle
	if err := syscall.DuplicateHandle(self, syscall.Handle(f.Fd()), self, &dup, 0, true, syscall.DUPLICATE_SAME_ACCESS); err != nil {
		return nil, fmt.Errorf("hand the data file to artio-extract: %w", err)
	}
	return &handoff{
		value: uint64(dup),
		attach: func(cmd *exec.Cmd) {
			if cmd.SysProcAttr == nil {
				cmd.SysProcAttr = &syscall.SysProcAttr{}
			}
			cmd.SysProcAttr.AdditionalInheritedHandles = append(cmd.SysProcAttr.AdditionalInheritedHandles, dup)
		},
		close: func() { _ = syscall.CloseHandle(dup) },
	}, nil
}
