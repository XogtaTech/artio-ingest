package kafkaread

import (
	"encoding/json"
	"fmt"
	// nosemgrep: go.lang.security.audit.crypto.math_random.math-random-used -- test-only: fixed-seed math/rand (NewSource(1)) makes reproducible decoder inputs
	"math/rand"
	"reflect"
	"sort"
	"testing"
)

// referenceDecode is the decoder the reader used before the typed one:
// json.Unmarshal into a generic map, then scalar() per declared column. It is
// kept here, unexported and unused by the package, as the definition of what
// the fast decoder must agree with.
func referenceDecode(columns []string, raw []byte) (vals []string, valid []bool, dropped []string, err error) {
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err != nil {
		return nil, nil, nil, err
	}
	vals = make([]string, len(columns))
	valid = make([]bool, len(columns))
	for i, name := range columns {
		v, ok := obj[name]
		if !ok || v == nil {
			continue
		}
		vals[i], valid[i] = scalar(v), true
	}
	for k := range obj {
		declared := false
		for _, name := range columns {
			if k == name {
				declared = true
			}
		}
		if !declared {
			dropped = append(dropped, k)
		}
	}
	sort.Strings(dropped)
	return
}

func TestDecodeMatchesReference(t *testing.T) {
	cols := []string{"id", "name", "amount", "ok", "tags", "meta", "note", "dup"}
	msgs := []string{
		`{"id":1,"name":"alice","amount":12.5,"ok":true}`,
		`{"id":12345678901234567890,"amount":1e21,"ok":false,"note":null}`,
		`{"id":-0,"amount":0.1,"name":""}`,
		`{"name":"a\"b\\c\n\u00e9\u0000","note":"tab\there"}`,
		`{"name":"héllo wörld 日本語","note":"\ud83d\ude00"}`,
		"{\"name\":\"bad\xffutf8\"}",
		`{"tags":["a",1,null,{"x":"<&>"}],"meta":{"b":1,"a":[true],"c":"<tag>"}}`,
		`{"meta":{}, "tags":[]}`,
		`{"dup":1,"dup":"two","name":"x","name":null}`,
		`{"extra":1,"extra2":{"z":1},"id":7,"extra":2}`,
		`{"ex\u0074ra":1,"i\u0064":9}`,
		`  {  "id" : 3 ,  "name" : "sp"  }  `,
		`{}`,
		`null`,
		` null `,
		`{"id":1e999}`,
		`{"id":1.0,"amount":100,"note":3.14159265358979}`,
		`{"id":1,"name":"unterminated}`,
		`{"id":1,}`,
		`[1,2]`,
		`"str"`,
		`42`,
		``,
		`{"id":1} {"id":2}`,
		`{"id":01}`,
		`{"nested":{"deep":{"deeper":["}","{","\"]"]}},"id":5}`,
	}
	d := newDecoder(cols)
	for _, m := range msgs {
		t.Run(fmt.Sprintf("%.30q", m), func(t *testing.T) {
			rv, rvalid, rdrop, rerr := referenceDecode(cols, []byte(m))
			vals := make([]string, len(cols))
			valid := make([]bool, len(cols))
			drop, err := d.decode([]byte(m), vals, valid, nil)
			if (rerr != nil) != (err != nil) {
				t.Fatalf("error disagreement: reference %v, decoder %v", rerr, err)
			}
			if rerr != nil {
				return
			}
			if !reflect.DeepEqual(rv, vals) || !reflect.DeepEqual(rvalid, valid) {
				t.Fatalf("values differ\nreference %q %v\ndecoder   %q %v", rv, rvalid, vals, valid)
			}
			sort.Strings(drop)
			if !reflect.DeepEqual(rdrop, drop) && (len(rdrop) != 0 || len(drop) != 0) {
				t.Fatalf("dropped differ: reference %v, decoder %v", rdrop, drop)
			}
		})
	}
}

// Generated messages cover the shapes a table of examples misses.
func TestDecodeMatchesReferenceRandom(t *testing.T) {
	cols := []string{"a", "b", "c", "d"}
	d := newDecoder(cols)
	rng := rand.New(rand.NewSource(1))
	keys := []string{"a", "b", "c", "d", "e", "f"}
	val := func() any {
		switch rng.Intn(8) {
		case 0:
			return nil
		case 1:
			return rng.Intn(2) == 0
		case 2:
			return rng.Int63() - rng.Int63()
		case 3:
			return rng.NormFloat64() * 1e6
		case 4:
			return []any{rng.Intn(10), "x<y", nil}
		case 5:
			return map[string]any{"k": rng.Intn(5), "j": "v&"}
		default:
			return fmt.Sprintf("s%d\"\\é\n", rng.Intn(1000))
		}
	}
	for n := 0; n < 5000; n++ {
		obj := map[string]any{}
		for i := rng.Intn(7); i > 0; i-- {
			obj[keys[rng.Intn(len(keys))]] = val()
		}
		raw, _ := json.Marshal(obj)
		rv, rvalid, _, rerr := referenceDecode(cols, raw)
		vals := make([]string, len(cols))
		valid := make([]bool, len(cols))
		_, err := d.decode(raw, vals, valid, nil)
		if rerr != nil || err != nil {
			t.Fatalf("%s: %v %v", raw, rerr, err)
		}
		if !reflect.DeepEqual(rv, vals) || !reflect.DeepEqual(rvalid, valid) {
			t.Fatalf("%s\nreference %q %v\ndecoder   %q %v", raw, rv, rvalid, vals, valid)
		}
	}
}

func TestDecodeRepeatedColumnName(t *testing.T) {
	d := newDecoder([]string{"x", "y", "x"})
	vals := make([]string, 3)
	valid := make([]bool, 3)
	if _, err := d.decode([]byte(`{"x":"v"}`), vals, valid, nil); err != nil {
		t.Fatal(err)
	}
	if vals[0] != "v" || vals[2] != "v" || valid[1] {
		t.Fatalf("got %q %v", vals, valid)
	}
}

var benchMsg = []byte(`{"id":1234567,"name":"alice smith","email":"alice@example.com","amount":123.45,"ok":true,"ts":"2026-11-09T10:11:12Z","city":"Hyderabad","note":null}`)
var benchCols = []string{"id", "name", "email", "amount", "ok", "ts", "city", "note"}

func BenchmarkDecodeTyped(b *testing.B) {
	d := newDecoder(benchCols)
	vals, valid := make([]string, 8), make([]bool, 8)
	for i := 0; i < b.N; i++ {
		d.decode(benchMsg, vals, valid, nil)
	}
}

func BenchmarkDecodeReference(b *testing.B) {
	for i := 0; i < b.N; i++ {
		referenceDecode(benchCols, benchMsg)
	}
}
