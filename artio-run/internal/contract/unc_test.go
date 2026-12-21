package contract

import "testing"

// A UNC path is a share on another machine on every OS, so it never takes the
// local-path default (egress permitted), however it is spelled.
func TestAUNCPathIsNeverLocal(t *testing.T) {
	for loc, want := range map[string]bool{
		`\\server\share\lake`:         false,
		`//server/share/lake`:         false,
		`\\?\UNC\server\share\lake`:   false,
		`\\.\pipe\x`:                  false,
		`/\server\share`:              false,
		`\/server/share`:              false,
		` \\server\share`:             false,
		`file:////server/share/lake`:  false,
		`file://server/share/lake`:    false,
		`file://localhost//server/sh`: false,
		`file:///\\server\share`:      false,
		`C:\lake`:                     true,
		`c:/lake`:                     true,
		`file://C:/lake`:              true,
		`file://localhost/srv/lake`:   true,
		`/srv/lake`:                   true,
		`file:///srv/lake`:            true,
	} {
		if got := LocalPath(loc); got != want {
			t.Errorf("LocalPath(%q) = %v, want %v", loc, got, want)
		}
	}
}
