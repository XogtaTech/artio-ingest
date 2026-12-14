package main

import (
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"

	"github.com/xogtatech/artio-ingest/artio-secrets/secretenv"
)

// The CSV every test here reads, and the protection it is read under: one
// column per mode whose output depends on the dataset name (fpe and
// pseudonymize at their default column scope) and one that does not (fpe at
// shared scope).
const (
	tweakCSV = "id,card,ssn,phone\n" +
		"1,4111111111111111,123-45-6789,5551234567\n" +
		"2,5500005555555559,987-65-4321,5559876543\n"
	tweakSpec = `[{"name":"card","class":"pci","mode":"fpe"},` +
		`{"name":"ssn","class":"pii","mode":"pseudonymize"},` +
		`{"name":"phone","class":"pii","mode":"fpe","tweak_scope":"shared"}]`
)

// filesTokens runs `files` from dir with -data spelled as given and returns
// the protected columns, or the exit code when the run is refused.
func filesTokens(t *testing.T, dir, data string, extra ...string) (map[string][]string, int) {
	t.Helper()
	t.Setenv(secretenv.AllowEnvVar, "")
	t.Setenv(FPEKeyEnv, "")
	t.Setenv(FPEKeyEnv+"_FILE", fpeKeyFile(t))
	t.Chdir(dir)
	out := filepath.Join(t.TempDir(), "o.parquet")
	args := append([]string{"-data", data, "-out", out, "-tokenize", tweakSpec}, extra...)
	if _, rc := stdoutOf(t, func() int { return runFiles(args) }); rc != 0 {
		return nil, rc
	}
	got := map[string][]string{}
	for _, c := range []string{"card", "ssn", "phone"} {
		got[c] = readColumn(t, out, c)
	}
	return got, 0
}

func tweakFixture(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "a.csv"), []byte(tweakCSV), 0o600); err != nil {
		t.Fatal(err)
	}
	return dir
}

// The tokens for tweakCSV under testFPEKey and -table claims. Golden: if this
// changes, every token already written under these settings stops joining
// with every token written after. Changing it is a migration, never a fix.
var claimsGolden = map[string][]string{
	"card":  {"3716426183073302", "2198402536469045"},
	"ssn":   {"psn_8c2f1addc3f2ebacbebe", "psn_3d65e184f7b53b4c7efc"},
	"phone": {"5668370999", "6041891945"},
}

// What files made of tweakCSV before -table was required, with -data spelled
// a.csv: the dataset was the path as typed. Taken from the release before
// this check; -table a.csv must keep producing it.
var pathSpelledGolden = map[string][]string{
	"card":  {"2489835240331726", "2822486485767450"},
	"ssn":   {"psn_8df238c7f0b3b7325700", "psn_760227825e1797ec35fc"},
	"phone": {"5668370999", "6041891945"},
}

// With -table, however -data is spelled, the tokens are the same, and they
// are the golden ones.
func TestFilesTokensDoNotDependOnHowThePathIsSpelled(t *testing.T) {
	dir := tweakFixture(t)
	spellings := []string{"a.csv", "./a.csv", filepath.Join(dir, "a.csv"),
		// Not filepath.Join, which would clean the ".." away.
		dir + string(filepath.Separator) + "sub" + string(filepath.Separator) + ".." +
			string(filepath.Separator) + "a.csv"}
	if err := os.Mkdir(filepath.Join(dir, "sub"), 0o700); err != nil {
		t.Fatal(err)
	}
	if runtime.GOOS == "windows" {
		spellings = append(spellings, `.\a.csv`, strings.ToUpper(filepath.Join(dir, "a.csv")))
	}
	for _, data := range spellings {
		got, rc := filesTokens(t, dir, data, "-table", "claims")
		if rc != 0 {
			t.Fatalf("-data %s: exit %d", data, rc)
		}
		if !reflect.DeepEqual(got, claimsGolden) {
			t.Errorf("-data %s: tokens %v, want %v", data, got, claimsGolden)
		}
	}
}

// Without -table, a column whose tokens depend on the dataset is refused
// rather than scoped to a path; -table with the old spelling reproduces what
// was made before, so already-tokenised data stays joinable.
func TestFilesRequiresTableWhenTheDatasetScopesTheTokens(t *testing.T) {
	dir := tweakFixture(t)
	for _, data := range []string{"a.csv", filepath.Join(dir, "a.csv")} {
		if _, rc := filesTokens(t, dir, data); rc != 2 {
			t.Fatalf("-data %s without -table: exit %d, want 2", data, rc)
		}
	}
	got, rc := filesTokens(t, t.TempDir(), filepath.Join(dir, "a.csv"), "-table", "a.csv")
	if rc != 0 || !reflect.DeepEqual(got, pathSpelledGolden) {
		t.Fatalf("-table a.csv: exit %d, tokens %v, want %v", rc, got, pathSpelledGolden)
	}
}

func TestDatasetBoundColumns(t *testing.T) {
	for spec, want := range map[string][]string{
		tweakSpec: {"card (fpe)", "ssn (pseudonymize)"},
		`[{"name":"e","mode":"encrypt","subject_column":"id","subject_type":"p","determinism":"none"}]`: {"e (encrypt)"},
		`[{"name":"p","mode":"fpe","tweak_scope":" Shared "}]`:                                          nil,
		`[{"name":"p","mode":"fpe","tweak_scope":"dataset"}]`:                                           {"p (fpe)"},
		`[{"name":"c","mode":"vault-token"},{"name":"m","mode":"mask"},{"name":"n","mode":"none"}]`:     nil,
		``:         nil,
		`not json`: nil,
	} {
		if got := datasetBoundColumns(spec); !reflect.DeepEqual(got, want) {
			t.Errorf("%s: %v, want %v", spec, got, want)
		}
	}
}

// A file read with no protection that depends on the dataset still takes its
// label from -data, as before: nothing here is a token.
func TestFilesWithoutDatasetBoundProtectionNeedsNoTable(t *testing.T) {
	dir := tweakFixture(t)
	t.Chdir(dir)
	out := filepath.Join(t.TempDir(), "o.parquet")
	for _, spec := range []string{"", `[{"name":"phone","class":"pii","mode":"fpe","tweak_scope":"shared"}]`,
		`[{"name":"card","class":"pci","mode":"mask","mask_keep_last":4}]`} {
		t.Setenv(FPEKeyEnv+"_FILE", fpeKeyFile(t))
		args := []string{"-data", "a.csv", "-out", out}
		if spec != "" {
			args = append(args, "-tokenize", spec)
		}
		if _, rc := stdoutOf(t, func() int { return runFiles(args) }); rc != 0 {
			t.Fatalf("%q: exit %d", spec, rc)
		}
	}
}
