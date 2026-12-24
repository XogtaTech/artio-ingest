package native

import (
	"context"
	"errors"
	"io"
	"testing"
	"time"
)

type fakeStore struct {
	have *objectInfo
	err  error
}

func (f fakeStore) upload(context.Context, string, string, map[string]string, string) error {
	return nil
}
func (f fakeStore) stat(context.Context, string) (*objectInfo, error)   { return f.have, f.err }
func (f fakeStore) open(context.Context, string) (io.ReadCloser, error) { return nil, f.err }
func (f fakeStore) formatTime(time.Time) string                         { return "" }

func TestOverwriteModes(t *testing.T) {
	at := time.Unix(1700000000, 500)
	file := fileEntry{rel: "a", size: 3, mtime: at}
	for _, c := range []struct {
		name, mode string
		store      fakeStore
		want       bool
	}{
		{"true asks nothing", "true", fakeStore{err: errors.New("not allowed to read")}, true},
		{"false, absent", "false", fakeStore{}, true},
		{"false, older there", "false", fakeStore{have: &objectInfo{size: 9, modified: at.Add(-time.Hour)}}, false},
		{"newer, absent", "ifSourceNewer", fakeStore{}, true},
		{"newer than the object", "ifSourceNewer", fakeStore{have: &objectInfo{size: 3, modified: at.Add(-time.Nanosecond)}}, true},
		{"the same file", "ifSourceNewer", fakeStore{have: &objectInfo{size: 3, modified: at}}, false},
		{"the same time, another size", "ifSourceNewer", fakeStore{have: &objectInfo{size: 4, modified: at}}, true},
		{"older than the object", "ifSourceNewer", fakeStore{have: &objectInfo{size: 4, modified: at.Add(time.Hour)}}, false},
	} {
		if got, err := needsSending(context.Background(), c.store, c.mode, "k", file); err != nil || got != c.want {
			t.Errorf("%s: %v, %v", c.name, got, err)
		}
	}
	// Not being allowed to look is not the file being absent.
	if _, err := needsSending(context.Background(), fakeStore{err: errors.New("403")}, "false", "k", file); err == nil {
		t.Error("a refused look was taken for an answer")
	}
}

func TestObjectTime(t *testing.T) {
	stored := time.Unix(1800000000, 0)
	at := time.Unix(1700000000, 123456789)
	for _, c := range []struct {
		md   map[string]string
		want time.Time
	}{
		{map[string]string{"mtime": (&s3Up{}).formatTime(at)}, at},
		{map[string]string{"Mtime": (&azureUp{}).formatTime(at)}, at}, // Azure gives names back capitalised
		{map[string]string{"mtime": "1700000000.5"}, time.Unix(1700000000, 500000000)},
		{map[string]string{"mtime": "yesterday"}, stored},
		{nil, stored},
	} {
		if got := newObjectInfo(nil, &stored, c.md).modified; !got.Equal(c.want) {
			t.Errorf("%v: %v, want %v", c.md, got, c.want)
		}
	}
}
