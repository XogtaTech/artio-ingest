// gen-customers writes the KYC customer profile: 50 columns, one row per
// customer, deterministic from the customer id so two runs agree and a
// day-2 delta can be derived by changing a few rows on purpose.
//
//	gen-customers -rows 10000000 -out /path/cust-%02d.csv -chunk 1000000
//	gen-customers -day2 -rows 10000000 -changed 100000 -out day2.csv
//
// Output is CSV for SQL*Loader (the Oracle image ships sqlldr); the DDL and
// control file beside this program describe the same 50 columns.
package main

import (
	"bufio"
	"flag"
	"fmt"
	"hash/fnv"
	// nosemgrep: go.lang.security.audit.crypto.math_random.math-random-used -- demo: synthetic data generator, not used for security
	"math/rand"
	"os"
	"strings"
	"time"
)

var (
	firstNames  = strings.Fields("James Mary Robert Patricia John Jennifer Michael Linda David Elizabeth William Barbara Richard Susan Joseph Jessica Thomas Sarah Charles Karen Priya Arjun Wei Mei Omar Fatima Kenji Yuki Liam Olivia Noah Emma Ava Lucas Amelia Mateo Sofia Ahmed Aisha Chen")
	lastNames   = strings.Fields("Smith Johnson Williams Brown Jones Garcia Miller Davis Rodriguez Martinez Hernandez Lopez Gonzalez Wilson Anderson Thomas Taylor Moore Jackson Martin Lee Perez Thompson White Harris Sanchez Clark Ramirez Lewis Robinson Patel Singh Kim Nguyen Chen Wang Khan Ali Tremblay Gagnon")
	streets     = strings.Fields("Main Oak Maple Cedar Pine Elm Lake King Queen Church Park Mill River Hill Bay Front Wellington Yonge Bloor Dundas")
	cities      = []string{"Toronto,ON", "Montreal,QC", "Vancouver,BC", "Calgary,AB", "Ottawa,ON", "Halifax,NS", "Edmonton,AB", "Winnipeg,MB", "Mississauga,ON", "Quebec City,QC", "Hamilton,ON", "Victoria,BC"}
	employers   = []string{"Maple Logistics", "Northern Foods", "Lakeview Health", "Summit Mining", "Harbour Media", "Prairie Grain Co", "Coastal Fisheries", "Boreal Software", "Aurora Retail", "Capital Transit"}
	occupations = []string{"Engineer", "Nurse", "Teacher", "Driver", "Analyst", "Clerk", "Manager", "Technician", "Consultant", "Retired", "Student", "Electrician"}
	segments    = []string{"MASS", "AFFLUENT", "PRIVATE", "SMALL-BIZ", "STUDENT"}
	channels    = []string{"BRANCH", "ONLINE", "MOBILE", "BROKER"}
	idTypes     = []string{"PASSPORT", "DRIVERS-LICENCE", "PR-CARD", "NATIONAL-ID"}
	incomeBands = []string{"<25K", "25-50K", "50-75K", "75-100K", "100-150K", "150-250K", ">250K"}
)

// Columns, in order. Keep DDL, control file and the header in step.
var columns = []string{
	"CUSTOMER_ID", "CUST_TYPE", "TITLE", "FIRST_NAME", "MIDDLE_NAME", "LAST_NAME", "SUFFIX", "GENDER", "DOB", "SSN",
	"NATIONALITY", "MARITAL_STATUS", "EMAIL", "PHONE_MOBILE", "PHONE_HOME", "PHONE_WORK", "ADDR_LINE1", "ADDR_LINE2", "CITY", "STATE_CD",
	"POSTAL_CD", "COUNTRY_CD", "RESIDENCE_SINCE", "EMPLOYER", "OCCUPATION", "INCOME_BAND", "EMPLOYMENT_STATUS", "ID_DOC_TYPE", "ID_DOC_NUMBER", "ID_DOC_EXPIRY",
	"ID_ISSUING_COUNTRY", "KYC_STATUS", "KYC_REVIEWED_ON", "KYC_RISK_RATING", "PEP_FLAG", "SANCTIONS_FLAG", "AML_RISK_SCORE", "SOURCE_OF_FUNDS", "BRANCH_CODE", "RELATIONSHIP_MGR_ID",
	"ONBOARDED_ON", "CHANNEL", "SEGMENT", "CREDIT_SCORE", "PREFERRED_LANG", "CONSENT_MARKETING", "LAST_LOGIN_TS", "STATUS", "UPDATED_TS", "CREATED_TS",
}

// Branches: 60 codes over 6 regions; the Postgres lookup table has the same set.
func branchCode(n int) string { return fmt.Sprintf("BR%03d", n) }

const branches = 60

func seeded(id int64) *rand.Rand {
	h := fnv.New64a()
	fmt.Fprintf(h, "cust-%d", id)
	return rand.New(rand.NewSource(int64(h.Sum64()))) // #nosec G115 G404 -- demo/benchmark data generator, never shipped in a product binary; seed reinterpretation, digit or byte packing of small bounded values; demo/benchmark data generator, never shipped in a product binary; deterministic seeded synthetic data, not a security use
}

func date(r *rand.Rand, from, to int) string {
	y := from + r.Intn(to-from+1)
	m := 1 + r.Intn(12)
	d := 1 + r.Intn(28)
	return fmt.Sprintf("%04d-%02d-%02d", y, m, d)
}

func digits(r *rand.Rand, n int) string {
	b := make([]byte, n)
	for i := range b {
		b[i] = byte('0' + r.Intn(10)) // #nosec G115 -- demo/benchmark data generator, never shipped in a product binary; seed reinterpretation, digit or byte packing of small bounded values
	}
	return string(b)
}

// ssn is nine digits in the shape a validator accepts: area not 000/666/9xx,
// group not 00, serial not 0000.
func ssn(r *rand.Rand) string {
	area := 1 + r.Intn(665)
	if area == 666 {
		area = 667
	}
	return fmt.Sprintf("%03d%02d%04d", area, 1+r.Intn(99), 1+r.Intn(9999))
}

func phone(r *rand.Rand) string {
	return fmt.Sprintf("%d%02d%s", 2+r.Intn(8), 10+r.Intn(89), digits(r, 7))
}

func row(id int64, day2 bool, changed bool, updatedOn string) []string {
	r := seeded(id)
	first, mid, last := firstNames[r.Intn(len(firstNames))], firstNames[r.Intn(len(firstNames))], lastNames[r.Intn(len(lastNames))]
	if r.Intn(3) == 0 {
		mid = ""
	}
	gender := "F"
	if r.Intn(2) == 0 {
		gender = "M"
	}
	title := map[string]string{"F": "Ms", "M": "Mr"}[gender]
	cityState := strings.SplitN(cities[r.Intn(len(cities))], ",", 2)
	postal := fmt.Sprintf("%c%d%c %d%c%d", 'A'+r.Intn(26), r.Intn(10), 'A'+r.Intn(26), r.Intn(10), 'A'+r.Intn(26), r.Intn(10))
	email := fmt.Sprintf("%s.%s%d@example.com", strings.ToLower(first), strings.ToLower(last), r.Intn(1000))
	branch := branchCode(1 + r.Intn(branches))
	created := date(r, 2005, 2024)
	updated := created
	status := "ACTIVE"
	kycStatus := "VERIFIED"
	segment := segments[r.Intn(len(segments))]
	if r.Intn(20) == 0 {
		kycStatus = "REVIEW"
	}
	if r.Intn(50) == 0 {
		status = "DORMANT"
	}
	if day2 && changed {
		// The day-2 change: a move (address, branch) or a status change,
		// which is what an SCD2 dimension exists to historise.
		updated = updatedOn
		switch r.Intn(3) {
		case 0:
			cityState = strings.SplitN(cities[(r.Intn(len(cities))+1)%len(cities)], ",", 2)
			branch = branchCode(1 + (r.Intn(branches)+7)%branches)
		case 1:
			segment = segments[(r.Intn(len(segments))+1)%len(segments)]
		default:
			status = "CLOSED"
		}
	}
	risk := []string{"LOW", "MEDIUM", "HIGH"}[r.Intn(3)]
	pep := "N"
	if r.Intn(200) == 0 {
		pep = "Y"
	}
	sanctions := "N"
	if r.Intn(1000) == 0 {
		sanctions = "Y"
	}
	consent := "N"
	if r.Intn(2) == 0 {
		consent = "Y"
	}
	return []string{
		fmt.Sprint(id), "INDIVIDUAL", title, first, mid, last, "", gender, date(r, 1940, 2004), ssn(r),
		"CA", []string{"SINGLE", "MARRIED", "DIVORCED", "WIDOWED"}[r.Intn(4)], email, phone(r), phone(r), phone(r),
		fmt.Sprintf("%d %s St", 1+r.Intn(9999), streets[r.Intn(len(streets))]), map[bool]string{true: fmt.Sprintf("Unit %d", 1+r.Intn(400)), false: ""}[r.Intn(3) == 0],
		cityState[0], cityState[1],
		postal, "CA", date(r, 2000, 2024), employers[r.Intn(len(employers))], occupations[r.Intn(len(occupations))], incomeBands[r.Intn(len(incomeBands))],
		[]string{"EMPLOYED", "SELF-EMPLOYED", "RETIRED", "STUDENT", "UNEMPLOYED"}[r.Intn(5)], idTypes[r.Intn(len(idTypes))], strings.ToUpper(fmt.Sprintf("%c%c%s", 'A'+r.Intn(26), 'A'+r.Intn(26), digits(r, 7))), date(r, 2026, 2034),
		"CA", kycStatus, date(r, 2023, 2026), risk, pep, sanctions, fmt.Sprint(r.Intn(100)), []string{"SALARY", "BUSINESS", "INHERITANCE", "INVESTMENT", "PENSION"}[r.Intn(5)], branch, fmt.Sprintf("RM%04d", 1+r.Intn(500)),
		created, channels[r.Intn(len(channels))], segment, fmt.Sprint(300 + r.Intn(600)), []string{"EN", "FR"}[r.Intn(2)], consent,
		fmt.Sprintf("%s %02d:%02d:%02d", date(r, 2026, 2026), r.Intn(24), r.Intn(60), r.Intn(60)), status, updated + " 00:00:00", created + " 00:00:00",
	}
}

func csvField(s string) string {
	if strings.ContainsAny(s, ",\"\n") {
		return `"` + strings.ReplaceAll(s, `"`, `""`) + `"`
	}
	return s
}

func main() {
	rows := flag.Int64("rows", 10_000_000, "customers")
	offset := flag.Int64("offset", 0, "first customer id minus one, for loading in chunks")
	out := flag.String("out", "customers-%02d.csv", "output path; with %d, one file per chunk")
	chunk := flag.Int64("chunk", 1_000_000, "rows per file when -out has %d")
	day2 := flag.Bool("day2", false, "write the day-2 snapshot: the same customers with -changed of them altered")
	day := flag.Int("day", 2, "with -day2, which business day the changes are for (2026-09-<day>): a different -changed customers change each day")
	changed := flag.Int64("changed", 100_000, "with -day2, how many customers change (every Nth)")
	header := flag.Bool("header", false, "write a header line")
	onlyChanged := flag.Bool("only-changed", false, "with -day2, write only the customers that changed")
	flag.Parse()

	updatedOn := fmt.Sprintf("2026-09-%02d", *day)
	every := int64(0)
	if *day2 && *changed > 0 {
		every = *rows / *changed
	}
	start := time.Now()
	var w *bufio.Writer
	var f *os.File
	open := func(n int) {
		name := *out
		if strings.Contains(name, "%") {
			name = fmt.Sprintf(name, n)
		}
		var err error
		if name == "-" {
			f = os.Stdout
		} else if f, err = os.Create(name); err != nil { // #nosec G304 -- demo/benchmark data generator, never shipped in a product binary; reads or writes the path its own flag names
			panic(err)
		}
		w = bufio.NewWriterSize(f, 4<<20)
		if *header {
			w.WriteString(strings.Join(columns, ",") + "\n")
		}
	}
	closeF := func() {
		if w != nil {
			w.Flush()
			if f != os.Stdout {
				f.Close()
			}
		}
	}
	files := 0
	for i := *offset + 1; i <= *offset+*rows; i++ {
		if w == nil || (strings.Contains(*out, "%") && (i-*offset-1)%*chunk == 0) {
			closeF()
			open(files)
			files++
		}
		// A different slice of customers each day: the day shifts which
		// of every Nth is taken, so day 3's movers are not day 2's.
		changedRow := every > 0 && (i+int64(*day))%every == 0
		if *onlyChanged && !changedRow {
			continue
		}
		fields := row(i, *day2, changedRow, updatedOn)
		for j, s := range fields {
			if j > 0 {
				w.WriteByte(',')
			}
			w.WriteString(csvField(s))
		}
		w.WriteByte('\n')
	}
	closeF()
	fmt.Fprintf(os.Stderr, "gen-customers: %d rows, %d columns, %d file(s) in %s\n", *rows, len(columns), files, time.Since(start).Round(time.Millisecond))
}
