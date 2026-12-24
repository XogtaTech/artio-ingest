// Command corrupt stands between artio-ship and the S3 server and changes one
// byte of every upload body it passes, as a bad link or a bad disk would.
// run.sh points artio-ship at it to see the transfer refused.
//
//	corrupt <listen> <host:port of the server> <cert.pem> <key.pem> <ca.pem>
package main

import (
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"io"
	"log"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
)

func main() {
	ca, err := os.ReadFile(os.Args[5])
	if err != nil {
		log.Fatal(err)
	}
	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(ca)
	proxy := httputil.NewSingleHostReverseProxy(&url.URL{Scheme: "https", Host: os.Args[2]})
	proxy.Transport = &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}}
	log.Fatal(http.ListenAndServeTLS(os.Args[1], os.Args[3], os.Args[4],
		http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method == http.MethodPut {
				body, err := io.ReadAll(r.Body)
				if err != nil {
					http.Error(w, err.Error(), http.StatusBadGateway)
					return
				}
				// The marker client.sh writes into the file this is for.
				body = bytes.Replace(body, []byte("intact"), []byte("INTACT"), 1)
				r.Body = io.NopCloser(bytes.NewReader(body))
			}
			proxy.ServeHTTP(w, r)
		})))
}
