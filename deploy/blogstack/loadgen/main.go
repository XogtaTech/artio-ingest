// Load the same deterministic rows into any supported engine.
//
// Everything is driven by -engine and -dsn, so the identical command that
// fills a local Docker source fills a managed cloud instance tomorrow — only
// the DSN changes. Rows are generated from the ordinal, so every engine gets
// byte-identical data and a difference downstream is a difference in the
// platform rather than in the fixture.
//
//   go run ./loadgen -engine postgres -dsn "postgres://snook:snookpw@localhost:5433/sourcedb" -rows 10000000
//   go run ./loadgen -engine sqlserver -dsn "sqlserver://sa:Snook_Passw0rd!@localhost:55543" -rows 10000000
//   go run ./loadgen -engine oracle  -dsn "oracle://system:snook@localhost:55544/FREEPDB1"  -rows 10000000
package main

import (
	"context"
	"database/sql"
	"flag"
	"fmt"
	"log"
	"os"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	mssql "github.com/microsoft/go-mssqldb"
	_ "github.com/sijms/go-ora/v2"
)

const table = "claim_10m"

// row builds record i. Deterministic: same i, same values, every engine.
func row(i int64, cards int64) (int64, int64, string, string, string, string, float64, string, string) {
	return i, // claim_id
		i % 2000000, // patient_id
		fmt.Sprintf("%010d", 1000000000+i%899999999), // provider_npi
		fmt.Sprintf("41111111111%05d", i%cards),      // card_number  (pci)
		fmt.Sprintf("%03d-%02d-%04d", 100+i%899, i%99, i%9999), // ssn (pii)
		fmt.Sprintf("212555%04d", i%10000),                     // phone (pii)
		float64((i*137)%9999999)/100.0,                         // claim_amount
		fmt.Sprintf("ICD%05d", i%50000),                        // diagnosis_cd
		fmt.Sprintf("2026-%02d-%02d", 1+i%12, 1+i%28)           // service_dt
}

const ddlPG = `
DROP TABLE IF EXISTS ` + table + `;
CREATE TABLE ` + table + ` (
  claim_id     BIGINT PRIMARY KEY,
  patient_id   BIGINT,
  provider_npi VARCHAR(10),
  card_number  VARCHAR(19),
  ssn          VARCHAR(11),
  phone        VARCHAR(20),
  claim_amount DECIMAL(12,2),
  diagnosis_cd VARCHAR(10),
  service_dt   VARCHAR(10)
);`

const ddlMSS = `
IF OBJECT_ID('` + table + `','U') IS NOT NULL DROP TABLE ` + table + `;
CREATE TABLE ` + table + ` (
  claim_id     BIGINT PRIMARY KEY,
  patient_id   BIGINT,
  provider_npi VARCHAR(10),
  card_number  VARCHAR(19),
  ssn          VARCHAR(11),
  phone        VARCHAR(20),
  claim_amount DECIMAL(12,2),
  diagnosis_cd VARCHAR(10),
  service_dt   VARCHAR(10)
);`

const ddlORA = `CREATE TABLE ` + table + ` (
  claim_id     NUMBER(19) PRIMARY KEY,
  patient_id   NUMBER(19),
  provider_npi VARCHAR2(10),
  card_number  VARCHAR2(19),
  ssn          VARCHAR2(11),
  phone        VARCHAR2(20),
  claim_amount NUMBER(12,2),
  diagnosis_cd VARCHAR2(10),
  service_dt   VARCHAR2(10)
)`

func loadPostgres(ctx context.Context, dsn string, rows, cards int64) error {
	conn, err := pgx.Connect(ctx, dsn)
	if err != nil {
		return err
	}
	defer conn.Close(ctx)
	for _, stmt := range strings.Split(ddlPG, ";") {
		if strings.TrimSpace(stmt) == "" {
			continue
		}
		if _, err := conn.Exec(ctx, stmt); err != nil {
			return fmt.Errorf("ddl: %w", err)
		}
	}
	var i int64
	src := pgx.CopyFromFunc(func() ([]any, error) {
		if i >= rows {
			return nil, nil
		}
		a, b, c, d, e, f, g, h, j := row(i, cards)
		i++
		return []any{a, b, c, d, e, f, g, h, j}, nil
	})
	n, err := conn.CopyFrom(ctx, pgx.Identifier{table},
		[]string{"claim_id", "patient_id", "provider_npi", "card_number", "ssn",
			"phone", "claim_amount", "diagnosis_cd", "service_dt"}, src)
	if err != nil {
		return err
	}
	log.Printf("copied %d rows", n)
	return nil
}

// loadSQL covers the engines reached through database/sql with batched multi-row
// inserts. Slower than COPY by design; these engines have no equivalent that a
// pure-Go driver can reach.
func loadSQL(driver, dsn, ddl string, rows, cards int64, batch int) error {
	db, err := sql.Open(driver, dsn)
	if err != nil {
		return err
	}
	defer db.Close()
	db.SetMaxOpenConns(1)
	if err := db.Ping(); err != nil {
		return err
	}
	if driver == "oracle" {
		_, _ = db.Exec("DROP TABLE " + table + " CASCADE CONSTRAINTS")
	}
	for _, stmt := range strings.Split(ddl, ";") {
		if strings.TrimSpace(stmt) == "" {
			continue
		}
		if _, err := db.Exec(stmt); err != nil {
			return fmt.Errorf("ddl: %w", err)
		}
	}

	ph := func(n int) string { // placeholder style differs per engine
		if driver == "oracle" {
			return fmt.Sprintf(":%d", n)
		}
		return fmt.Sprintf("@p%d", n)
	}

	for start := int64(0); start < rows; start += int64(batch) {
		end := start + int64(batch)
		if end > rows {
			end = rows
		}
		var sb strings.Builder
		args := make([]any, 0, batch*9)
		sb.WriteString("INSERT INTO " + table + " (claim_id,patient_id,provider_npi,card_number,ssn,phone,claim_amount,diagnosis_cd,service_dt) VALUES ")
		n := 1
		for i := start; i < end; i++ {
			if i > start {
				sb.WriteString(",")
			}
			sb.WriteString("(")
			for k := 0; k < 9; k++ {
				if k > 0 {
					sb.WriteString(",")
				}
				sb.WriteString(ph(n))
				n++
			}
			sb.WriteString(")")
			a, b, c, d, e, f, g, h, j := row(i, cards)
			args = append(args, a, b, c, d, e, f, g, h, j)
		}
		if _, err := db.Exec(sb.String(), args...); err != nil {
			return fmt.Errorf("insert at %d: %w", start, err)
		}
		if (start/int64(batch))%20 == 0 {
			log.Printf("  %d / %d", end, rows)
		}
	}
	return nil
}

// loadMSSQLBulk uses TDS bulk copy. Batched inserts cannot work here: SQL
// Server caps a request at 2100 parameters, which at nine columns is 233 rows
// and 43,000 round trips for ten million.
func loadMSSQLBulk(dsn string, rows, cards int64) error {
	db, err := sql.Open("sqlserver", dsn)
	if err != nil {
		return err
	}
	defer db.Close()
	if err := db.Ping(); err != nil {
		return err
	}
	for _, stmt := range strings.Split(ddlMSS, ";") {
		if strings.TrimSpace(stmt) == "" {
			continue
		}
		if _, err := db.Exec(stmt); err != nil {
			return fmt.Errorf("ddl: %w", err)
		}
	}

	txn, err := db.Begin()
	if err != nil {
		return err
	}
	stmt, err := txn.Prepare(mssql.CopyIn(table, mssql.BulkOptions{},
		"claim_id", "patient_id", "provider_npi", "card_number", "ssn",
		"phone", "claim_amount", "diagnosis_cd", "service_dt"))
	if err != nil {
		return err
	}
	for i := int64(0); i < rows; i++ {
		a, b, c, d, e, f, g, h, j := row(i, cards)
		if _, err := stmt.Exec(a, b, c, d, e, f, g, h, j); err != nil {
			return fmt.Errorf("bulk at %d: %w", i, err)
		}
		if i%1000000 == 0 && i > 0 {
			log.Printf("  %d / %d", i, rows)
		}
	}
	if _, err := stmt.Exec(); err != nil {
		return err
	}
	if err := stmt.Close(); err != nil {
		return err
	}
	return txn.Commit()
}

func main() {
	engine := flag.String("engine", "", "postgres | sqlserver | oracle")
	dsn := flag.String("dsn", "", "connection string")
	rows := flag.Int64("rows", 10000000, "rows to load")
	cards := flag.Int64("cards", 500000, "distinct card numbers")
	batch := flag.Int("batch", 500, "rows per insert for non-COPY engines")
	flag.Parse()

	start := time.Now()
	var err error
	switch *engine {
	case "postgres":
		err = loadPostgres(context.Background(), *dsn, *rows, *cards)
	case "sqlserver":
		err = loadMSSQLBulk(*dsn, *rows, *cards)
	case "oracle":
		err = loadSQL("oracle", *dsn, ddlORA, *rows, *cards, *batch)
	default:
		fmt.Fprintln(os.Stderr, "-engine must be postgres, sqlserver or oracle")
		os.Exit(2)
	}
	if err != nil {
		log.Fatalf("%s: %v", *engine, err)
	}
	d := time.Since(start)
	log.Printf("%s: %d rows in %.1fs (%.0f rows/s)", *engine, *rows, d.Seconds(),
		float64(*rows)/d.Seconds())
}
