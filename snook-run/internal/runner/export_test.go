package runner

import "github.com/XogtaTech/snook-obs/trace"

// Accessors for span internals the tests assert on.
func spanName(s *trace.Span) string         { return trace.NameOf(s) }
func spanStatus(s *trace.Span) trace.Status { return trace.StatusOf(s) }
