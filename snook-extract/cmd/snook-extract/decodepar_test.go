package main

import (
	"testing"

	"github.com/XogtaTech/snook-decode/config"
	"github.com/xogtatech/gomainframe/copybook"
)

// Dividing a file wrongly does not fail, it returns a different number of rows.
// A gap drops records, an overlap duplicates them, and both produce a Parquet
// file that reads perfectly well and is wrong. So the division is checked for
// the three properties that make it safe, over a spread of awkward sizes.
func TestRecordSpansCoverEveryByteExactlyOnce(t *testing.T) {
	for _, tc := range []struct {
		name         string
		size, recLen int64
		workers      int
	}{
		{"even split", 4890, 489, 10},
		{"records do not divide by workers", 4890, 489, 7},
		{"one worker", 4890, 489, 1},
		{"more workers than records", 978, 489, 8},
		{"exactly one record", 489, 489, 4},
		{"trailing partial record", 4890 + 100, 489, 4},
		{"wide record, many workers", 24450000000, 489, 12},
	} {
		t.Run(tc.name, func(t *testing.T) {
			spans := recordSpans(tc.size, tc.recLen, tc.workers)
			if len(spans) == 0 {
				t.Fatal("no spans")
			}
			if spans[0].start != 0 {
				t.Fatalf("first span starts at %d, not 0", spans[0].start)
			}
			if last := spans[len(spans)-1]; last.end != tc.size {
				t.Fatalf("last span ends at %d, file is %d", last.end, tc.size)
			}
			for i, s := range spans {
				if s.start >= s.end {
					t.Fatalf("span %d is empty: %+v", i, s)
				}
				if i > 0 && s.start != spans[i-1].end {
					t.Fatalf("span %d starts at %d, previous ended at %d",
						i, s.start, spans[i-1].end)
				}
				// Every boundary but the last must fall on a record.
				if i > 0 && s.start%tc.recLen != 0 {
					t.Fatalf("span %d starts mid-record at %d", i, s.start)
				}
			}
			if len(spans) > tc.workers {
				t.Fatalf("%d spans for %d workers", len(spans), tc.workers)
			}
		})
	}
}

// A file smaller than one record still has to be read, by somebody.
func TestRecordSpansDegradeToASingleRange(t *testing.T) {
	spans := recordSpans(100, 489, 8)
	if len(spans) != 1 || spans[0].start != 0 || spans[0].end != 100 {
		t.Fatalf("got %+v, want one span over the whole file", spans)
	}
	if got := recordSpans(0, 489, 8); got != nil {
		t.Fatalf("empty file gave %+v", got)
	}
	if got := recordSpans(4890, 0, 8); got != nil {
		t.Fatalf("zero record length gave %+v", got)
	}
}

// Every refusal is a case where a record cannot be decoded without knowing
// something about the records before it. Splitting such a file does not fail —
// it writes a file of plausible rubbish — so each guard is stated as a test
// rather than left to the reader of the switch.
func TestParallelSafeRefusesWhatCannotBeSplit(t *testing.T) {
	root, err := copybook.Parse("       01  R.\n           05  A  PIC X(4).\n")
	if err != nil {
		t.Fatal(err)
	}
	if err := copybook.Layout(root); err != nil {
		t.Fatal(err)
	}

	base := config.Config{RecordFormat: config.FormatFixed}
	if why, ok := parallelSafe(base, root, false); !ok {
		t.Fatalf("a plain fixed-length file was refused: %s", why)
	}

	for _, tc := range []struct {
		name string
		cfg  config.Config
		gz   bool
	}{
		{"gzip flag", config.Config{RecordFormat: config.FormatFixed, InputGzip: true}, false},
		{"gzip on disk", base, true},
		{"record length field", config.Config{RecordFormat: config.FormatFixed, RecordLengthField: "LEN"}, false},
		{"generated record id", config.Config{RecordFormat: config.FormatFixed, GenerateRecordId: true}, false},
		{"segment ids", config.Config{RecordFormat: config.FormatFixed, SegmentIdLevel0: "01"}, false},
		{"variable framing", config.Config{RecordFormat: config.FormatRDW}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			why, ok := parallelSafe(tc.cfg, root, tc.gz)
			if ok {
				t.Fatal("accepted a file that cannot be split")
			}
			if why == "" {
				t.Fatal("refused without saying why")
			}
		})
	}
}
