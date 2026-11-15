// Command delivery-app is the smallest possible service that still has
// something worth delivering: a health endpoint for Kubernetes probes and a
// version endpoint that reports the exact build that is running. The version
// string is the tag the GitOps repository points at, which is what makes the
// "is prod running what I think it is running" question answerable.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"time"
)

// Injected at build time with -ldflags "-X main.version=...".
var (
	version   = "dev"
	commit    = "none"
	builtAt   = "unknown"
	startedAt = time.Now().UTC()
)

type versionResponse struct {
	Version   string `json:"version"`
	Commit    string `json:"commit"`
	BuiltAt   string `json:"builtAt"`
	StartedAt string `json:"startedAt"`
}

func writeJSON(w http.ResponseWriter, code int, payload any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	if err := json.NewEncoder(w).Encode(payload); err != nil {
		log.Printf("write response: %v", err)
	}
}

func healthz(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

func versionHandler(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, versionResponse{
		Version:   version,
		Commit:    commit,
		BuiltAt:   builtAt,
		StartedAt: startedAt.Format(time.RFC3339),
	})
}

func index(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	fmt.Fprintf(w, "delivery-app %s (%s)\n", version, commit)
}

// newMux keeps route wiring testable without binding a port.
func newMux() *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("/", index)
	mux.HandleFunc("/healthz", healthz)
	mux.HandleFunc("/version", versionHandler)
	return mux
}

func main() {
	addr := flag.String("addr", envOr("PORT", "8080"), "listen address, host:port")
	flag.Parse()

	srv := &http.Server{
		Addr:              ":" + *addr,
		Handler:           newMux(),
		ReadHeaderTimeout: 5 * time.Second,
	}
	log.Printf("delivery-app %s (%s) listening on :%s", version, commit, *addr)
	if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		log.Fatalf("server: %v", err)
	}
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}
