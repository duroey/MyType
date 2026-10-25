package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

var testNow = time.Date(2026, 10, 23, 12, 0, 0, 0, time.UTC)

const testToken = "1111111111111111111111111111111111111111111111111111111111111111"

type roundTripFunc func(*http.Request) (*http.Response, error)

// RoundTrip allows in-memory tests while production endpoint validation stays enabled.
func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

// fixtureConfig creates only temporary synthetic credentials and an enabled priced test provider.
func fixtureConfig(t *testing.T) Config {
	t.Helper()
	dir := t.TempDir()
	c := defaultConfig()
	c.StateFile = filepath.Join(dir, "state", "quota.json")
	c.EnableInference = true
	c.ProviderBillingVerified = true
	c.BudgetMicroUSD = 70000
	c.Chat.Enabled = true
	c.Chat.ProviderVerified = true
	c.Chat.Endpoint = "https://api.deepseek.com/chat/completions"
	c.Chat.APIKeyFile = filepath.Join(dir, "chat.key")
	c.Chat.Models = map[string]string{"mytype-polish": "deepseek-v4-flash"}
	c.Chat.InputPricePerMillionTokensMicroUSD = 300000
	c.Chat.OutputPricePerMillionTokensMicroUSD = 1200000
	c.Chat.RequestChargeMicroUSD = 7000
	if err := os.WriteFile(c.Chat.APIKeyFile, []byte("synthetic-upstream-key"), 0600); err != nil {
		t.Fatal(err)
	}
	return c
}

// fixtureStore creates a durable isolated token without exposing a production credential.
func fixtureStore(t *testing.T, c Config) *Store {
	t.Helper()
	s, err := openStore(c)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s.Close() })
	if err = s.AddToken("friend", digestToken(testToken), testNow.Add(24*time.Hour), testNow); err != nil {
		t.Fatal(err)
	}
	return s
}

// fixtureGateway applies production validation but substitutes only network transport in tests.
func fixtureGateway(t *testing.T, c Config, s *Store, rt http.RoundTripper) *Gateway {
	t.Helper()
	g, err := newGateway(c, s, rt, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	g.now = func() time.Time { return testNow }
	return g
}

// callGateway sends a synthetic authenticated request through the actual HTTP handler.
func callGateway(g *Gateway, method, path, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	r.Header.Set("Authorization", "Bearer "+testToken)
	r.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	g.ServeHTTP(w, r)
	return w
}

// chatJSON uses the same fields emitted by the current Swift OpenAI-compatible client.
func chatJSON(stream bool) string {
	b, _ := json.Marshal(map[string]any{"model": "mytype-polish", "messages": []map[string]string{{"role": "user", "content": "hello"}}, "stream": stream, "stream_options": map[string]bool{"include_usage": true}})
	return string(b)
}

// response supplies a local synthetic upstream response with a precise content type.
func response(status int, media, body string) *http.Response {
	return &http.Response{StatusCode: status, Header: http.Header{"Content-Type": []string{media}}, Body: io.NopCloser(strings.NewReader(body))}
}

// TestDisabledNeverCallsUpstream verifies the default deployment cannot create paid traffic.
func TestDisabledNeverCallsUpstream(t *testing.T) {
	c := fixtureConfig(t)
	c.EnableInference = false
	c.BudgetMicroUSD = 0
	c.Chat.APIKeyFile = filepath.Join(t.TempDir(), "does-not-exist")
	s := fixtureStore(t, c)
	var calls atomic.Int32
	g := fixtureGateway(t, c, s, roundTripFunc(func(*http.Request) (*http.Response, error) { calls.Add(1); return nil, errors.New("must not call") }))
	for _, path := range []string{"/v1/chat/completions", "/v1/asr/volcano", "/v1/audio/transcriptions"} {
		method := http.MethodPost
		if path == "/v1/asr/volcano" {
			method = http.MethodGet
		}
		if w := callGateway(g, method, path, chatJSON(true)); w.Code != 503 {
			t.Fatalf("%s status=%d", path, w.Code)
		}
	}
	if calls.Load() != 0 || s.state.ReservedMicroUSD != 0 {
		t.Fatal("disabled service caused upstream work or quota changes")
	}
}

// TestAuthenticationRevocationExpiry checks all authenticated routes without using network services.
func TestAuthenticationRevocationExpiry(t *testing.T) {
	c := fixtureConfig(t)
	s := fixtureStore(t, c)
	g := fixtureGateway(t, c, s, roundTripFunc(func(*http.Request) (*http.Response, error) { return nil, errors.New("unused") }))
	for _, token := range []string{"", "Bearer invalid", "Bearer " + strings.Repeat("2", 64)} {
		r := httptest.NewRequest(http.MethodGet, "/v1/usage", nil)
		r.Header.Set("Authorization", token)
		w := httptest.NewRecorder()
		g.ServeHTTP(w, r)
		if w.Code != 401 {
			t.Fatalf("invalid authorization status=%d", w.Code)
		}
	}
	if w := callGateway(g, http.MethodGet, "/v1/models", ""); w.Code != 200 {
		t.Fatal("valid token rejected")
	}
	g.now = func() time.Time { return testNow.Add(25 * time.Hour) }
	if w := callGateway(g, http.MethodGet, "/v1/usage", ""); w.Code != 401 {
		t.Fatal("expired token accepted")
	}
	g.now = func() time.Time { return testNow }
	if err := s.RevokeToken("friend"); err != nil {
		t.Fatal(err)
	}
	if w := callGateway(g, http.MethodGet, "/v1/usage", ""); w.Code != 401 {
		t.Fatal("revoked token accepted")
	}
}

// TestChatCapsAndNoHeaderPassthrough verifies server policy replaces user-controlled billing inputs.
func TestChatCapsAndNoHeaderPassthrough(t *testing.T) {
	c := fixtureConfig(t)
	s := fixtureStore(t, c)
	var observed map[string]any
	g := fixtureGateway(t, c, s, roundTripFunc(func(r *http.Request) (*http.Response, error) {
		if r.URL.String() != c.Chat.Endpoint || r.Header.Get("Authorization") != "Bearer synthetic-upstream-key" || r.Header.Get("X-Api-Key") != "" {
			t.Error("unexpected upstream destination or credentials")
		}
		if err := json.NewDecoder(r.Body).Decode(&observed); err != nil {
			t.Error(err)
		}
		return response(200, "application/json", `{"choices":[{"index":0,"message":{"role":"assistant","content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":2,"completion_tokens":1,"total_tokens":3}}`), nil
	}))
	r := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(chatJSON(false)))
	r.Header.Set("Content-Type", "application/json")
	r.Header.Set("Authorization", "Bearer "+testToken)
	r.Header.Set("X-Api-Key", "client-cannot-override")
	w := httptest.NewRecorder()
	g.ServeHTTP(w, r)
	if w.Code != 200 || observed["model"] != "deepseek-v4-flash" || observed["max_tokens"] != float64(c.Chat.MaxOutputTokens) {
		t.Fatalf("unexpected bounded chat result status=%d", w.Code)
	}
	thinking, ok := observed["thinking"].(map[string]any)
	if !ok || thinking["type"] != "disabled" {
		t.Fatal("default polishing unexpectedly enabled reasoning")
	}
	if s.state.ReservedMicroUSD != c.Chat.RequestChargeMicroUSD {
		t.Fatal("request was not durably prepaid")
	}
	for _, body := range []string{
		`{"model":"mytype-polish","messages":[{"role":"user","content":"hi"}],"max_tokens":99999}`,
		`{"model":"mytype-polish","messages":[{"role":"user","content":"hi"}],"max_tokens":1,"max_completion_tokens":1}`,
		`{"model":"mytype-polish","messages":[{"role":"user","content":"hi"}],"base_url":"https://attacker.example"}`,
		`{"model":"https://attacker.example","messages":[{"role":"user","content":"hi"}]}`,
		`{"model":"mytype-polish","messages":[{"role":"user","content":"hi"}],"thinking":{"type":"enabled"}}`,
	} {
		if w := callGateway(g, http.MethodPost, "/v1/chat/completions", body); w.Code != 400 {
			t.Fatalf("unsafe request status=%d", w.Code)
		}
	}
}

// TestBothTokenCapFields verifies either client cap is accepted separately and never raises the server cap.
func TestBothTokenCapFields(t *testing.T) {
	c := fixtureConfig(t)
	s := fixtureStore(t, c)
	g := fixtureGateway(t, c, s, roundTripFunc(func(*http.Request) (*http.Response, error) { return nil, nil }))
	for _, name := range []string{"max_tokens", "max_completion_tokens"} {
		var request ChatRequest
		body := `{"model":"mytype-polish","messages":[{"role":"user","content":"hi"}],"` + name + `":17}`
		if err := json.Unmarshal([]byte(body), &request); err != nil {
			t.Fatal(err)
		}
		b, err := g.prepareChat(request)
		if err != nil {
			t.Fatal(err)
		}
		var upstream map[string]any
		_ = json.Unmarshal(b, &upstream)
		if upstream["max_tokens"] != float64(17) {
			t.Fatal("client lower cap was not preserved")
		}
	}
}

// TestSSECompletionAndFailures prevents partial output from being mislabeled as successful.
func TestSSECompletionAndFailures(t *testing.T) {
	start := "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hello\"}}]}\n\n"
	finish := "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
	for _, test := range []struct {
		name, stream string
		complete     bool
	}{
		{"complete", start + finish + "data: [DONE]\n\n", true},
		{"missing-done", start + finish, false},
		{"error-before-done", start + "data: {\"error\":{\"message\":\"private diagnostic\"}}\n\ndata: [DONE]\n\n", false},
		{"truncated", start + "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n", false},
		{"premature-done", start + "data: [DONE]\n\n", false},
	} {
		t.Run(test.name, func(t *testing.T) {
			c := fixtureConfig(t)
			s := fixtureStore(t, c)
			g := fixtureGateway(t, c, s, roundTripFunc(func(*http.Request) (*http.Response, error) {
				return response(200, "text/event-stream", test.stream), nil
			}))
			w := callGateway(g, http.MethodPost, "/v1/chat/completions", chatJSON(true))
			if w.Code != 200 || strings.Contains(w.Body.String(), "data: [DONE]") != test.complete {
				t.Fatalf("incorrect completion signaling status=%d", w.Code)
			}
			if strings.Contains(w.Body.String(), "private diagnostic") {
				t.Fatal("upstream error details leaked")
			}
			if s.state.ReservedMicroUSD != c.Chat.RequestChargeMicroUSD {
				t.Fatal("failed stream refunded its reservation")
			}
		})
	}
}

// TestOversizedRequestAndResponse checks hard memory bounds before and after the upstream call.
func TestOversizedRequestAndResponse(t *testing.T) {
	c := fixtureConfig(t)
	s := fixtureStore(t, c)
	var calls atomic.Int32
	g := fixtureGateway(t, c, s, roundTripFunc(func(*http.Request) (*http.Response, error) {
		calls.Add(1)
		return response(200, "application/json", strings.Repeat("x", int(c.MaxResponseBytes)+1)), nil
	}))
	body := `{"model":"mytype-polish","messages":[{"role":"user","content":"` + strings.Repeat("x", int(c.MaxJSONBodyBytes)) + `"}]}`
	if w := callGateway(g, http.MethodPost, "/v1/chat/completions", body); w.Code != 413 {
		t.Fatalf("oversized request status=%d", w.Code)
	}
	if calls.Load() != 0 {
		t.Fatal("oversized request reached upstream")
	}
	if w := callGateway(g, http.MethodPost, "/v1/chat/completions", chatJSON(false)); w.Code != 502 {
		t.Fatal("oversized response accepted")
	}
}

// TestRedirectBlocked proves a vendor redirect cannot forward credentials to another origin.
func TestRedirectBlocked(t *testing.T) {
	c := fixtureConfig(t)
	s := fixtureStore(t, c)
	var calls atomic.Int32
	g := fixtureGateway(t, c, s, roundTripFunc(func(*http.Request) (*http.Response, error) {
		calls.Add(1)
		resp := response(302, "text/plain", "")
		resp.Header.Set("Location", "https://attacker.example/steal")
		return resp, nil
	}))
	if w := callGateway(g, http.MethodPost, "/v1/chat/completions", chatJSON(false)); w.Code != 502 {
		t.Fatal("redirect was accepted")
	}
	if calls.Load() != 1 {
		t.Fatal("redirect caused an additional request")
	}
}

// TestCancellationStopsUpstream demonstrates disconnect propagation without issuing real requests.
func TestCancellationStopsUpstream(t *testing.T) {
	c := fixtureConfig(t)
	s := fixtureStore(t, c)
	entered := make(chan struct{})
	canceled := make(chan struct{})
	g := fixtureGateway(t, c, s, roundTripFunc(func(r *http.Request) (*http.Response, error) {
		close(entered)
		<-r.Context().Done()
		close(canceled)
		return nil, r.Context().Err()
	}))
	ctx, cancel := context.WithCancel(context.Background())
	r := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(chatJSON(false))).WithContext(ctx)
	r.Header.Set("Content-Type", "application/json")
	r.Header.Set("Authorization", "Bearer "+testToken)
	done := make(chan struct{})
	go func() { g.ServeHTTP(httptest.NewRecorder(), r); close(done) }()
	<-entered
	cancel()
	select {
	case <-canceled:
	case <-time.After(time.Second):
		t.Fatal("upstream was not canceled")
	}
	<-done
}

// TestAtomicBudgetSurvivesRestart checks concurrent reservations and durable daily limits together.
func TestAtomicBudgetSurvivesRestart(t *testing.T) {
	c := fixtureConfig(t)
	c.BudgetMicroUSD = 14000
	s := fixtureStore(t, c)
	var accepted atomic.Int32
	var group sync.WaitGroup
	for i := 0; i < 20; i++ {
		group.Add(1)
		go func() {
			defer group.Done()
			if s.Reserve(digestToken(testToken), 7000, testNow) == nil {
				accepted.Add(1)
			}
		}()
	}
	group.Wait()
	if accepted.Load() != 2 || s.state.ReservedMicroUSD != 14000 {
		t.Fatal("concurrent reservation overshot budget")
	}
	if err := s.Close(); err != nil {
		t.Fatal(err)
	}
	restarted, err := openStore(c)
	if err != nil {
		t.Fatal(err)
	}
	defer restarted.Close()
	if err = restarted.Reserve(digestToken(testToken), 7000, testNow); err == nil {
		t.Fatal("restart reset spent budget")
	}
	if restarted.state.Tokens["friend"].TotalRequests != 2 {
		t.Fatal("restart lost request counts")
	}
}

// TestDailyAndConcurrencyLimits checks independent user and global limits plus offline locking.
func TestDailyAndConcurrencyLimits(t *testing.T) {
	c := fixtureConfig(t)
	c.PerUserDailyRequests = 1
	s := fixtureStore(t, c)
	if extra, err := openStore(c); err == nil {
		extra.Close()
		t.Fatal("second process state lock succeeded")
	}
	end, err := s.Begin(digestToken(testToken), testNow)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = s.Begin(digestToken(testToken), testNow); err == nil {
		t.Fatal("per-user concurrency not enforced")
	}
	end()
	end()
	if err = s.Reserve(digestToken(testToken), 7000, testNow); err != nil {
		t.Fatal(err)
	}
	if err = s.Reserve(digestToken(testToken), 7000, testNow); err == nil {
		t.Fatal("daily limit not enforced")
	}
	if err = s.Close(); err != nil {
		t.Fatal(err)
	}
	restarted, err := openStore(c)
	if err != nil {
		t.Fatal(err)
	}
	defer restarted.Close()
	if err = restarted.Reserve(digestToken(testToken), 7000, testNow); err == nil {
		t.Fatal("restart reset daily count")
	}
}

// TestConfigRejectsUntrustedUpstreamsAndUnderpricing tests the production policy, not mock exceptions.
func TestConfigRejectsUntrustedUpstreamsAndUnderpricing(t *testing.T) {
	for _, endpoint := range []string{"http://api.deepseek.com/chat/completions", "https://api.deepseek.com.attacker.example/chat/completions", "https://127.0.0.1/chat/completions", "https://key@api.deepseek.com/chat/completions", "https://api.deepseek.com:443/chat/completions", "https://api.deepseek.com/chat/completions?next=https://example.com", "https://api.deepseek.com/chat/%63ompletions"} {
		c := fixtureConfig(t)
		c.Chat.Endpoint = endpoint
		if c.validate() == nil {
			t.Fatalf("unsafe endpoint accepted: %s", endpoint)
		}
	}
	c := fixtureConfig(t)
	c.Chat.RequestChargeMicroUSD = 1
	if c.validate() == nil {
		t.Fatal("underpriced reservation accepted")
	}
	c = fixtureConfig(t)
	c.ExpireAt = "2028-01-01T00:00:00Z"
	if c.validate() == nil {
		t.Fatal("service expiry extension accepted")
	}
}

// TestTokenFilesAndPrivateSecrets exercises the actual offline CLI without credential output.
func TestTokenFilesAndPrivateSecrets(t *testing.T) {
	c := fixtureConfig(t)
	c.EnableInference = false
	configPath := filepath.Join(t.TempDir(), "config.json")
	b, _ := json.Marshal(c)
	if err := os.WriteFile(configPath, b, 0600); err != nil {
		t.Fatal(err)
	}
	privateOut := t.TempDir()
	if err := os.Chmod(privateOut, 0700); err != nil {
		t.Fatal(err)
	}
	out := filepath.Join(privateOut, "friend.token")
	var logs bytes.Buffer
	if err := run([]string{"init-token", "--config", configPath, "--id", "friend", "--out", out, "--expires-at", maximumExpiry}, &logs); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(out)
	if err != nil {
		t.Fatal(err)
	}
	info, _ := os.Stat(out)
	if len(strings.TrimSpace(string(raw))) != 64 || info.Mode().Perm() != 0600 || logs.Len() != 0 {
		t.Fatal("token output is not private and silent")
	}
	state, _ := os.ReadFile(c.StateFile)
	if bytes.Contains(state, bytes.TrimSpace(raw)) {
		t.Fatal("raw token persisted in quota state")
	}
	if err = run([]string{"init-token", "--config", configPath, "--id", "other", "--out", out}, &logs); err == nil {
		t.Fatal("existing token file overwritten")
	}
	if err = run([]string{"revoke-token", "--config", configPath, "--id", "friend"}, &logs); err != nil {
		t.Fatal(err)
	}
	s, err := openStore(c)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if _, err = s.Authenticate(digestToken(strings.TrimSpace(string(raw))), time.Now()); err == nil {
		t.Fatal("CLI revocation did not persist")
	}
	if err = os.Chmod(c.Chat.APIKeyFile, 0644); err != nil {
		t.Fatal(err)
	}
	if _, err = readSecret(c.Chat.APIKeyFile); err == nil {
		t.Fatal("public secret file accepted")
	}
}

// rewriteTransport redirects only test traffic while the configured production URL stays validated.
func rewriteTransport(t *testing.T, local string) http.RoundTripper {
	t.Helper()
	target, err := url.Parse(local)
	if err != nil {
		t.Fatal(err)
	}
	return roundTripFunc(func(r *http.Request) (*http.Response, error) {
		copy := r.Clone(r.Context())
		rewritten := *r.URL
		rewritten.Scheme, rewritten.Host = target.Scheme, target.Host
		copy.URL = &rewritten
		copy.Host = target.Host
		return http.DefaultTransport.RoundTrip(copy)
	})
}
