package main

import (
	"context"
	"crypto/tls"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"
)

type Gateway struct {
	config       Config
	store        *Store
	client       *http.Client
	chatKey      string
	audioHeaders http.Header
	logs         io.Writer
	logMu        sync.Mutex
	now          func() time.Time
	baseContext  context.Context
	shutdown     context.CancelFunc
	requests     sync.WaitGroup
}

// newGateway validates fixed upstreams before loading private server-held credentials.
func newGateway(c Config, store *Store, transport http.RoundTripper, logs io.Writer) (*Gateway, error) {
	if err := c.validate(); err != nil {
		return nil, err
	}
	if transport == nil {
		transport = &http.Transport{
			Proxy:                 nil,
			DialContext:           (&net.Dialer{Timeout: time.Duration(c.UpstreamTimeoutSeconds) * time.Second, KeepAlive: 30 * time.Second}).DialContext,
			TLSClientConfig:       &tls.Config{MinVersion: tls.VersionTLS12},
			TLSHandshakeTimeout:   time.Duration(c.UpstreamTimeoutSeconds) * time.Second,
			ResponseHeaderTimeout: time.Duration(c.UpstreamTimeoutSeconds) * time.Second,
			MaxIdleConns:          c.GlobalConcurrency, MaxIdleConnsPerHost: c.GlobalConcurrency,
			IdleConnTimeout:   time.Duration(c.IdleTimeoutSeconds) * time.Second,
			ForceAttemptHTTP2: true,
		}
	}
	if logs == nil {
		logs = io.Discard
	}
	baseContext, shutdown := context.WithCancel(context.Background())
	g := &Gateway{config: c, store: store, logs: logs, now: time.Now, baseContext: baseContext, shutdown: shutdown,
		client: &http.Client{Transport: transport, Timeout: time.Duration(c.UpstreamTimeoutSeconds) * time.Second,
			CheckRedirect: func(*http.Request, []*http.Request) error { return errors.New("upstream redirects are forbidden") }}}
	if c.EnableInference && c.Chat.Enabled {
		key, err := readSecret(c.Chat.APIKeyFile)
		if err != nil {
			return nil, err
		}
		g.chatKey = key
	}
	if c.EnableInference && c.Audio.Enabled {
		headers, err := loadAudioHeaders(c.Audio)
		if err != nil {
			return nil, err
		}
		g.audioHeaders = headers
	}
	return g, nil
}

// ServeHTTP exposes only fixed public endpoints and logs status codes without request data.
func (g *Gateway) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	g.requests.Add(1)
	defer g.requests.Done()
	ctx, cancel := context.WithCancel(r.Context())
	if r.URL.Path != "/v1/asr/volcano" {
		stop := context.AfterFunc(g.baseContext, cancel)
		defer stop()
	}
	defer cancel()
	r = r.WithContext(ctx)
	status := &statusWriter{ResponseWriter: w}
	defer func() { g.logf("status=%d\n", status.statusCode()) }()
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	if g.baseContext.Err() != nil {
		writeAPIError(status, 503, "service_stopping")
		return
	}
	if r.URL.RawQuery != "" {
		writeAPIError(status, 400, "query_not_supported")
		return
	}
	if r.URL.Path == "/healthz" {
		if !requireMethod(status, r, http.MethodGet) {
			return
		}
		writeJSON(status, 200, map[string]string{"status": "ok"})
		return
	}
	if r.URL.Path != "/v1/models" && r.URL.Path != "/v1/usage" && r.URL.Path != "/v1/chat/completions" && r.URL.Path != "/v1/audio/transcriptions" && r.URL.Path != "/v1/asr/volcano" {
		writeAPIError(status, 404, "not_found")
		return
	}
	hash, err := g.authenticate(r)
	if err != nil {
		writeError(status, err)
		return
	}
	switch r.URL.Path {
	case "/v1/models":
		if !requireMethod(status, r, http.MethodGet) {
			return
		}
		ids := make([]string, 0, len(g.config.Chat.Models))
		for alias := range g.config.Chat.Models {
			ids = append(ids, alias)
		}
		sort.Strings(ids)
		models := make([]map[string]string, 0, len(ids))
		for _, id := range ids {
			models = append(models, map[string]string{"id": id, "object": "model"})
		}
		writeJSON(status, 200, map[string]any{"object": "list", "data": models})
	case "/v1/usage":
		if !requireMethod(status, r, http.MethodGet) {
			return
		}
		usage, err := g.store.Usage(hash, g.now())
		if err != nil {
			writeError(status, err)
			return
		}
		writeJSON(status, 200, usage)
	case "/v1/chat/completions":
		if !requireMethod(status, r, http.MethodPost) {
			return
		}
		if !g.ready(status, g.config.Chat.Enabled, g.chatKey != "") {
			return
		}
		end, err := g.store.Begin(hash, g.now())
		if err != nil {
			writeError(status, err)
			return
		}
		defer end()
		g.chat(status, r, hash)
	case "/v1/asr/volcano":
		if !requireMethod(status, r, http.MethodGet) {
			return
		}
		if !g.ready(status, g.config.Audio.Enabled, g.audioHeaders != nil) {
			return
		}
		end, err := g.store.Begin(hash, g.now())
		if err != nil {
			writeError(status, err)
			return
		}
		defer end()
		g.volcano(status, r, hash)
	default:
		writeAPIError(status, 503, "batch_audio_not_supported")
	}
}

// logf serializes all gateway diagnostics, including HTTP and WebSocket events.
func (g *Gateway) logf(format string, args ...any) {
	g.logMu.Lock()
	defer g.logMu.Unlock()
	fmt.Fprintf(g.logs, format, args...)
}

// authenticate accepts a single generated Bearer token and never forwards client headers.
func (g *Gateway) authenticate(r *http.Request) (string, error) {
	values := r.Header.Values("Authorization")
	if len(values) != 1 || !strings.HasPrefix(values[0], "Bearer ") {
		return "", &APIError{401, "invalid_token"}
	}
	raw := strings.TrimPrefix(values[0], "Bearer ")
	if len(raw) != 64 {
		return "", &APIError{401, "invalid_token"}
	}
	if _, err := hex.DecodeString(raw); err != nil {
		return "", &APIError{401, "invalid_token"}
	}
	hash := digestToken(raw)
	_, err := g.store.Authenticate(hash, g.now())
	return hash, err
}

// ready enforces both provider opt-in and the hard service expiry before any upstream work.
func (g *Gateway) ready(w http.ResponseWriter, enabled, configured bool) bool {
	expiry, _ := time.Parse(time.RFC3339, g.config.ExpireAt)
	if !g.now().Before(expiry) {
		writeAPIError(w, 403, "service_expired")
		return false
	}
	if !g.config.EnableInference || !g.config.ProviderBillingVerified || !enabled || !configured {
		writeAPIError(w, 503, "provider_not_configured")
		return false
	}
	return true
}

// requireMethod prevents unsupported verbs from reaching business logic.
func requireMethod(w http.ResponseWriter, r *http.Request, expected string) bool {
	if r.Method == expected {
		return true
	}
	w.Header().Set("Allow", expected)
	writeAPIError(w, 405, "method_not_allowed")
	return false
}

// writeJSON sends a bounded application-generated object without upstream diagnostic bodies.
func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

// writeAPIError emits stable machine-readable error codes without sensitive details.
func writeAPIError(w http.ResponseWriter, status int, code string) {
	writeJSON(w, status, map[string]any{"error": map[string]string{"code": code, "message": code}})
}

// writeError translates internal failures while keeping filesystem and upstream details private.
func writeError(w http.ResponseWriter, err error) {
	var api *APIError
	if errors.As(err, &api) {
		writeAPIError(w, api.Status, api.Code)
		return
	}
	if errors.Is(err, context.DeadlineExceeded) {
		writeAPIError(w, 504, "upstream_timeout")
		return
	}
	writeAPIError(w, 503, "service_unavailable")
}

type statusWriter struct {
	http.ResponseWriter
	status int
}

// WriteHeader records the first application status for content-free access logs.
func (w *statusWriter) WriteHeader(status int) {
	if w.status == 0 {
		w.status = status
		w.ResponseWriter.WriteHeader(status)
	}
}

// Write preserves ResponseWriter semantics while recording an implicit successful status.
func (w *statusWriter) Write(b []byte) (int, error) {
	if w.status == 0 {
		w.WriteHeader(200)
	}
	return w.ResponseWriter.Write(b)
}

// Flush exposes streaming through the wrapper without buffering the response body.
func (w *statusWriter) Flush() {
	if w.status == 0 {
		w.WriteHeader(200)
	}
	_ = http.NewResponseController(w.ResponseWriter).Flush()
}

// Unwrap lets HTTP response controllers reach connection hijacking and write deadlines.
func (w *statusWriter) Unwrap() http.ResponseWriter { return w.ResponseWriter }

// statusCode includes WebSocket upgrades performed through the underlying writer.
func (w *statusWriter) statusCode() int {
	if w.status == 0 {
		return 200
	}
	return w.status
}
