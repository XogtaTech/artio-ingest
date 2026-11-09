package kafkaread

import (
	"encoding/json"
	"fmt"
	"strconv"
	"unicode/utf8"
)

// decoder turns a message into the declared columns without building a
// map[string]any per message. At 150 bytes a message the map, the boxed
// values and the key strings were most of the cost of reading, and none of it
// is needed: the columns are known up front, so a message is scanned once and
// each declared value is written straight to its slot.
//
// What it must not change is the values. The reference is json.Unmarshal into
// a generic map followed by scalar(), and the decoder agrees with it on
// everything a producer can send: a message is rejected exactly when
// json.Valid rejects it, the last of a duplicated key wins, a number goes
// through float64 (so 12345678901234567890 renders as the float does, in both
// paths), and an object or array is re-marshalled the way scalar() does.
// Anything unusual — an escaped string, a nested value — is handed to
// encoding/json itself rather than reimplemented, so only the common, flat,
// escape-free case runs on the fast path.
type decoder struct {
	cols  map[string][]int // column name -> positions (a name may repeat)
	ncols int
}

func newDecoder(columns []string) *decoder {
	d := &decoder{cols: make(map[string][]int, len(columns)), ncols: len(columns)}
	for i, c := range columns {
		d.cols[c] = append(d.cols[c], i)
	}
	return d
}

// decode fills vals and valid (both len ncols; valid false is null) for one
// message and appends the undeclared keys it saw, each once, to dropped.
func (d *decoder) decode(raw []byte, vals []string, valid []bool, dropped []string) ([]string, error) {
	for i := range valid {
		valid[i] = false
		vals[i] = ""
	}
	if !json.Valid(raw) {
		// Let encoding/json say why, so the error reads as it always has.
		var obj map[string]any
		err := json.Unmarshal(raw, &obj)
		if err == nil {
			err = fmt.Errorf("invalid JSON")
		}
		return dropped, fmt.Errorf("message is not a JSON object: %w", err)
	}
	p := skipSpace(raw, 0)
	if raw[p] == 'n' {
		return dropped, nil // the literal null decodes to a nil map: every column null
	}
	if raw[p] != '{' {
		var obj map[string]any
		err := json.Unmarshal(raw, &obj)
		return dropped, fmt.Errorf("message is not a JSON object: %w", err)
	}
	p++
	var seen []string
	for {
		p = skipSpace(raw, p)
		if raw[p] == '}' {
			return append(dropped, seen...), nil
		}
		if raw[p] == ',' {
			p = skipSpace(raw, p+1)
		}
		// Key.
		ks, ke, esc := scanString(raw, p)
		p = ke
		var key string
		var kb []byte
		if esc {
			if err := json.Unmarshal(raw[ks-1:ke], &key); err != nil {
				return dropped, fmt.Errorf("message is not a JSON object: %w", err)
			}
		} else {
			kb = raw[ks : ke-1]
		}
		p = skipSpace(raw, p) + 1 // the colon
		p = skipSpace(raw, p)
		vs := p
		p = skipValue(raw, p)
		ve := p

		var slots []int
		if esc {
			slots = d.cols[key]
		} else {
			slots = d.cols[string(kb)] // no allocation: map lookup on a converted slice
		}
		if len(slots) == 0 {
			if esc {
				seen = noteDropped(seen, key)
			} else {
				seen = noteDropped(seen, string(kb))
			}
			continue
		}
		s, ok, err := scalarOf(raw[vs:ve])
		if err != nil {
			return dropped, err
		}
		for _, i := range slots {
			vals[i], valid[i] = s, ok
		}
	}
}

func noteDropped(seen []string, k string) []string {
	for _, s := range seen {
		if s == k {
			return seen
		}
	}
	return append(seen, k)
}

func skipSpace(b []byte, p int) int {
	for p < len(b) && (b[p] == ' ' || b[p] == '\t' || b[p] == '\n' || b[p] == '\r') {
		p++
	}
	return p
}

// scanString reads the string whose opening quote is at p. It returns the
// start of the contents, the index just past the closing quote, and whether
// the contents contain an escape (or bytes encoding/json would rewrite).
func scanString(b []byte, p int) (start, end int, special bool) {
	p++
	start = p
	for ; ; p++ {
		switch c := b[p]; {
		case c == '"':
			return start, p + 1, special
		case c == '\\':
			special = true
			p++
		case c >= utf8.RuneSelf:
			special = true // let encoding/json decide about invalid UTF-8
		}
	}
}

// skipValue returns the index just past the value starting at p. The input
// has already passed json.Valid, so it only has to find where the value ends.
func skipValue(b []byte, p int) int {
	switch b[p] {
	case '"':
		_, e, _ := scanString(b, p)
		return e
	case '{', '[':
		depth := 0
		for ; p < len(b); p++ {
			switch b[p] {
			case '"':
				_, e, _ := scanString(b, p)
				p = e - 1
			case '{', '[':
				depth++
			case '}', ']':
				depth--
				if depth == 0 {
					return p + 1
				}
			}
		}
		return p
	default:
		for p < len(b) {
			switch b[p] {
			case ',', '}', ']', ' ', '\t', '\n', '\r':
				return p
			}
			p++
		}
		return p
	}
}

// scalarOf renders one raw JSON value as scalar() would render the value
// json.Unmarshal produced for it. ok is false for null.
func scalarOf(v []byte) (string, bool, error) {
	switch v[0] {
	case 'n':
		return "", false, nil
	case 't':
		return "true", true, nil
	case 'f':
		return "false", true, nil
	case '"':
		s, e, special := scanString(v, 0)
		if !special {
			return string(v[s : e-1]), true, nil
		}
		var str string
		if err := json.Unmarshal(v, &str); err != nil {
			return "", false, err
		}
		return str, true, nil
	case '{', '[':
		var x any
		if err := json.Unmarshal(v, &x); err != nil {
			return "", false, err
		}
		return scalar(x), true, nil
	default:
		f, err := strconv.ParseFloat(string(v), 64)
		if err != nil {
			// Unmarshal into any fails the same way for 1e999.
			return "", false, fmt.Errorf("number %s: %w", v, err)
		}
		return scalar(f), true, nil
	}
}
