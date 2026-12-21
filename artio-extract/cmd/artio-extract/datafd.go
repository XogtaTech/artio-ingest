package main

import (
	"errors"
	"flag"

	"github.com/xogtatech/artio-ingest/artio-extract/internal/datafile"
)

// addDataFDFlag is -data-fd: the data file, already opened and verified by
// artio-run, as an inherited descriptor (Unix) or handle (Windows). With it,
// -data names the file for the record and every read goes to the open file,
// never to the path (internal/datafile).
func addDataFDFlag(fs *flag.FlagSet) *int64 {
	return fs.Int64("data-fd", -1,
		"read -data from this inherited descriptor (Unix) or handle (Windows), which artio-run opened and verified, never from the path")
}

func adoptDataFD(fd int64, path string) error {
	if fd < 0 {
		return nil
	}
	if path == "" {
		return errors.New("-data-fd needs -data, the path it was opened from")
	}
	return datafile.FromDescriptor(path, uint64(fd))
}
