// cryptobench measures both directions of the vault at scale: sealing values
// under per-subject keys, and opening them again.
//
// Both are measured because they answer different questions and have different
// shapes. Encryption is the nightly load — it mints on first sight and resolves
// after — and it is what the pipeline does. Decryption is the read path,
// authorised separately, and nothing had ever measured it.
//
// Work is done in chunks so memory stays bounded: ten million ciphertexts held
// at once would be most of a gigabyte before anything useful happened.
package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"os"
	"time"

	keyring "github.com/xogtatech/artio-keyring/client"
)

func main() {
	var (
		n           = flag.Int("n", 10_000_000, "values to seal and open")
		chunk       = flag.Int("chunk", 200_000, "values per phase before moving on")
		endpoint    = flag.String("endpoint", "http://localhost:18090", "vault base URL")
		dataset     = flag.String("dataset", "cryptobench", "dataset name recorded by the vault")
		concurrency = flag.Int("concurrency", 2, "requests in flight")
		prefix      = flag.String("prefix", "", "subject prefix; a fresh one mints, a used one resolves")
		skipWarm    = flag.Bool("skip-warm", false, "measure the first pass only")
	)
	flag.Parse()

	cap := os.Getenv("ARTIO_KEYRING_RESTRICTED_CAPABILITY")
	if cap == "" {
		log.Fatal("ARTIO_KEYRING_RESTRICTED_CAPABILITY is not set; decryption is gated and will 403")
	}
	if *prefix == "" {
		*prefix = fmt.Sprintf("cb%d", time.Now().UnixNano())
	}

	c, err := keyring.New(keyring.Options{
		Endpoint: *endpoint, Dataset: *dataset,
		RestrictedCapability: cap, Concurrency: *concurrency,
	})
	if err != nil {
		log.Fatal(err)
	}
	ctx := context.Background()

	var sealCold, sealWarm, open time.Duration
	subjects := make([]string, *chunk)
	values := make([]string, *chunk)

	for done := 0; done < *n; done += *chunk {
		size := *chunk
		if rem := *n - done; rem < size {
			size = rem
		}
		for i := 0; i < size; i++ {
			subjects[i] = fmt.Sprintf("%s:%d", *prefix, done+i)
			values[i] = fmt.Sprintf("SURNAME-%d", done+i)
		}
		s, v := subjects[:size], values[:size]

		t0 := time.Now()
		sealed, err := c.Encrypt(ctx, s, v, "none")
		if err != nil {
			log.Fatalf("encrypt at %d: %v", done, err)
		}
		sealCold += time.Since(t0)

		if !*skipWarm {
			t0 = time.Now()
			if _, err := c.Encrypt(ctx, s, v, "none"); err != nil {
				log.Fatalf("re-encrypt at %d: %v", done, err)
			}
			sealWarm += time.Since(t0)
		}

		t0 = time.Now()
		opened, err := c.Decrypt(ctx, s, sealed)
		if err != nil {
			log.Fatalf("decrypt at %d: %v", done, err)
		}
		open += time.Since(t0)

		// Verified rather than assumed: a benchmark that measured a vault
		// returning the wrong plaintext quickly would be worse than no number.
		for i := 0; i < size; i += size/16 + 1 {
			if opened[i] != v[i] {
				log.Fatalf("round trip at %d: got %q, want %q", done+i, opened[i], v[i])
			}
		}
		fmt.Fprintf(os.Stderr, "\r  %d/%d", done+size, *n)
	}
	fmt.Fprintln(os.Stderr)

	rate := func(d time.Duration) float64 {
		if d == 0 {
			return 0
		}
		return float64(*n) / d.Seconds()
	}
	fmt.Printf("values\t%d\n", *n)
	fmt.Printf("encrypt_cold_s\t%.2f\t%.0f/s\n", sealCold.Seconds(), rate(sealCold))
	if !*skipWarm {
		fmt.Printf("encrypt_warm_s\t%.2f\t%.0f/s\n", sealWarm.Seconds(), rate(sealWarm))
	}
	fmt.Printf("decrypt_s\t%.2f\t%.0f/s\n", open.Seconds(), rate(open))
}
