package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// TestVolcanoInitPreservesBytes catches rewriting of the client's initialization message.
func TestVolcanoInitPreservesBytes(t *testing.T) {
	payload := append([]byte("\n  "), initialAudioFrame()[8:]...)
	frame := volcanoFrame([]byte{0x11, 0x10, 0x10, 0}, payload)
	actual, err := validateVolcanoInit(frame, 16384)
	if err != nil || !bytes.Equal(actual, frame) {
		t.Fatalf("initialization bytes changed: %v", err)
	}
}

// TestVolcanoInitRejectsAmbiguousKeys prevents different parsers from pricing different PCM formats.
func TestVolcanoInitRejectsAmbiguousKeys(t *testing.T) {
	for _, tc := range []struct{ from, to string }{
		{`"rate":16000`, `"rate":8000,"Rate":16000`},
		{`"rate":16000`, `"rate":8000,"rate":16000`},
		{`"rate":16000`, `"Rate":16000`},
		{`"bits":16`, `"bits":8,"bitſ":16`},
	} {
		payload := bytes.Replace(initialAudioFrame()[8:], []byte(tc.from), []byte(tc.to), 1)
		if _, err := validateVolcanoInit(volcanoFrame([]byte{0x11, 0x10, 0x10, 0}, payload), 16384); err == nil {
			t.Errorf("ambiguous PCM format accepted: %s", tc.to)
		}
	}
}

// TestVolcanoRelaysOpaqueMessages catches parsing, rewriting, or premature termination of vendor messages.
func TestVolcanoRelaysOpaqueMessages(t *testing.T) {
	for _, tc := range []struct {
		name string
		typ  websocket.MessageType
		data []byte
	}{
		{"bare_completion", websocket.MessageBinary, []byte{0x11, 0xf0, 0x10, 0}},
		{"positive_final_sequence", websocket.MessageBinary, serverAudioFrame(3, 3, `{"result":{"text":"synthetic"}}`)},
		{"zero_final_sequence", websocket.MessageBinary, serverAudioFrame(3, 0, `{"result":{"text":"synthetic"}}`)},
		{"terminal_then_trailer", websocket.MessageBinary, serverAudioFrame(4, 0, `{"result":{"text":"synthetic"}}`)},
		{"vendor_text", websocket.MessageText, []byte("synthetic vendor diagnostic")},
		{"unknown_binary", websocket.MessageBinary, []byte{0xff, 0x42, 0x00}},
		{"empty_binary", websocket.MessageBinary, nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := audioConfig(t)
			s := fixtureStore(t, c)
			initial := initialAudioFrame()
			audio := volcanoFrame([]byte{0x11, 0x20, 0, 0}, []byte{1, 2, 3, 4})
			end := volcanoFrame([]byte{0x11, 0x22, 0, 0}, nil)
			trailer := serverAudioFrame(0, 0, `{"vendor_extension":"trailer"}`)
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				conn, err := websocket.Accept(w, r, nil)
				if err != nil {
					t.Error(err)
					return
				}
				defer conn.CloseNow()
				ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
				defer cancel()
				for _, expected := range [][]byte{initial, audio, end} {
					typ, data, err := conn.Read(ctx)
					if err != nil || typ != websocket.MessageBinary || !bytes.Equal(data, expected) {
						t.Errorf("client message changed or lost: %v", err)
						return
					}
				}
				if err = conn.Write(ctx, tc.typ, tc.data); err != nil {
					return
				}
				if err = conn.Write(ctx, websocket.MessageBinary, trailer); err != nil {
					return
				}
				_ = conn.Close(websocket.StatusNormalClosure, "done")
			}))
			defer upstream.Close()
			g := fixtureGateway(t, c, s, rewriteTransport(t, upstream.URL))
			gateway := httptest.NewServer(g)
			defer gateway.Close()
			conn, ctx := dialAudio(t, gateway.URL)
			for _, frame := range [][]byte{initial, audio, end} {
				if err := conn.Write(ctx, websocket.MessageBinary, frame); err != nil {
					t.Fatal(err)
				}
			}
			typ, data, err := conn.Read(ctx)
			if err != nil || typ != tc.typ || !bytes.Equal(data, tc.data) {
				t.Fatalf("vendor message changed or lost: %v; got type=%v header=%x", err, typ, data[:min(4, len(data))])
			}
			typ, data, err = conn.Read(ctx)
			if err != nil || typ != websocket.MessageBinary || !bytes.Equal(data, trailer) {
				t.Fatalf("relay stopped at a business-level final marker: %v", err)
			}
			_, _, err = conn.Read(ctx)
			if websocket.CloseStatus(err) != websocket.StatusNormalClosure {
				t.Fatalf("normal upstream close changed: %v", err)
			}
		})
	}
}

// TestVolcanoRelaysLargeCumulativeSnapshots preserves messages beyond the old small-session limits.
//
// Args:
//
//	t: Isolated relay context using only local HTTP servers and synthetic credentials.
func TestVolcanoRelaysLargeCumulativeSnapshots(t *testing.T) {
	c := audioConfig(t)
	c.Audio.MaxFrameBytes = 262144
	c.Audio.MaxSessionResponseBytes = 536870912
	s := fixtureStore(t, c)
	payload := `{"result":{"text":"` + strings.Repeat("测", 32768) + `"}}`
	frames := make([][]byte, 12)
	for i := range frames {
		flags := byte(1)
		if i == len(frames)-1 {
			flags = 3
		}
		frames[i] = serverAudioFrame(flags, int32(i+1), payload)
	}
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.CloseNow()
		ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
		defer cancel()
		for range 2 {
			if _, _, err = conn.Read(ctx); err != nil {
				t.Error(err)
				return
			}
		}
		for _, frame := range frames {
			if err = conn.Write(ctx, websocket.MessageBinary, frame); err != nil {
				t.Error(err)
				return
			}
		}
		_ = conn.Close(websocket.StatusNormalClosure, "")
	}))
	defer upstream.Close()
	g := fixtureGateway(t, c, s, rewriteTransport(t, upstream.URL))
	gateway := httptest.NewServer(g)
	defer gateway.Close()
	conn, ctx := dialAudio(t, gateway.URL)
	conn.SetReadLimit(c.Audio.MaxFrameBytes)
	for _, frame := range [][]byte{initialAudioFrame(), volcanoFrame([]byte{0x11, 0x22, 0, 0}, nil)} {
		if err := conn.Write(ctx, websocket.MessageBinary, frame); err != nil {
			t.Fatal(err)
		}
	}
	var received int
	for i, expected := range frames {
		typ, actual, err := conn.Read(ctx)
		if err != nil || typ != websocket.MessageBinary || !bytes.Equal(actual, expected) {
			t.Fatalf("large snapshot %d changed or was lost: %v", i, err)
		}
		if len(actual) <= 65536 {
			t.Fatal("fixture did not exercise the old per-message limit")
		}
		received += len(actual)
	}
	if received <= 1048576 {
		t.Fatal("fixture did not exercise the old cumulative response limit")
	}
	if _, _, err := conn.Read(ctx); websocket.CloseStatus(err) != websocket.StatusNormalClosure {
		t.Fatalf("large response session did not finish normally: %v", err)
	}
	s.mu.Lock()
	reserved, requests := s.state.ReservedMicroUSD, s.state.Tokens["friend"].TotalRequests
	s.mu.Unlock()
	if reserved != c.Audio.SessionChargeMicroUSD || requests != 1 {
		t.Fatal("response volume changed the fixed session reservation or request count")
	}
}

// TestVolcanoCloseAndDiagnostics preserves close codes while excluding private payloads from logs.
func TestVolcanoCloseAndDiagnostics(t *testing.T) {
	const sentinel = "PRIVATE-SYNTHETIC-PAYLOAD"
	for _, code := range []websocket.StatusCode{websocket.StatusNormalClosure, websocket.StatusPolicyViolation, websocket.StatusNoStatusRcvd, 4001} {
		t.Run(strconv.Itoa(int(code)), func(t *testing.T) {
			c := audioConfig(t)
			s := fixtureStore(t, c)
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				conn, err := websocket.Accept(w, r, nil)
				if err != nil {
					t.Error(err)
					return
				}
				defer conn.CloseNow()
				_, _, _ = conn.Read(r.Context())
				_ = conn.Write(r.Context(), websocket.MessageBinary, serverAudioFrame(0, 0, `{"text":"`+sentinel+`"}`))
				_ = conn.Close(code, sentinel)
			}))
			defer upstream.Close()
			g := fixtureGateway(t, c, s, rewriteTransport(t, upstream.URL))
			var logs bytes.Buffer
			g.logs = &logs
			done := make(chan struct{})
			gateway := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				defer close(done)
				g.ServeHTTP(w, r)
			}))
			defer gateway.Close()
			conn, ctx := dialAudio(t, gateway.URL)
			if err := conn.Write(ctx, websocket.MessageBinary, initialAudioFrame()); err != nil {
				t.Fatal(err)
			}
			if _, _, err := conn.Read(ctx); err != nil {
				t.Fatal(err)
			}
			_, _, err := conn.Read(ctx)
			if websocket.CloseStatus(err) != code {
				t.Fatalf("upstream close code changed: %v", err)
			}
			var closeError websocket.CloseError
			if code != websocket.StatusNoStatusRcvd && (!errors.As(err, &closeError) || closeError.Reason != sentinel) {
				t.Fatal("upstream close reason was changed")
			}
			select {
			case <-done:
			case <-ctx.Done():
				t.Fatal("handler did not drain")
			}
			for _, secret := range []string{sentinel, testToken, "synthetic-volcano-key", "must-not-forward"} {
				if strings.Contains(logs.String(), secret) {
					t.Fatal("private data leaked into diagnostics")
				}
			}
			var found bool
			for _, line := range strings.Split(logs.String(), "\n") {
				var event struct {
					Event              string `json:"event"`
					UpstreamHTTPStatus int    `json:"upstream_http_status"`
					Output             struct {
						Frames    int64 `json:"frames"`
						Bytes     int64 `json:"bytes"`
						CloseCode int   `json:"close_code"`
					} `json:"output"`
				}
				if json.Unmarshal([]byte(line), &event) == nil && event.Event == "audio_relay" {
					found = true
					if event.UpstreamHTTPStatus != 101 || event.Output.Frames != 1 || event.Output.Bytes == 0 || event.Output.CloseCode != int(code) {
						t.Fatalf("missing transport diagnostics: %+v", event)
					}
				}
			}
			if !found {
				t.Fatal("missing audio relay diagnostic event")
			}
		})
	}
}

// TestAudioDisabledDoesNotDialOrCharge keeps voice opt-in independent of an enabled chat service.
func TestAudioDisabledDoesNotDialOrCharge(t *testing.T) {
	c := audioConfig(t)
	c.Audio.Enabled = false
	s := fixtureStore(t, c)
	var calls atomic.Int32
	g := fixtureGateway(t, c, s, roundTripFunc(func(*http.Request) (*http.Response, error) {
		calls.Add(1)
		return nil, context.Canceled
	}))
	w := callGateway(g, http.MethodGet, "/v1/asr/volcano", "")
	if w.Code != 503 || calls.Load() != 0 || s.state.ReservedMicroUSD != 0 {
		t.Fatal("disabled voice relay reached or charged an upstream")
	}
}

// TestVolcanoRelayLimits closes both sockets on response overflow or session timeout.
func TestVolcanoRelayLimits(t *testing.T) {
	for _, test := range []string{"response_bytes", "session_timeout"} {
		t.Run(test, func(t *testing.T) {
			c := audioConfig(t)
			c.Audio.MaxSessionSeconds = 1
			c.Audio.MaxSessionResponseBytes = c.Audio.MaxFrameBytes
			s := fixtureStore(t, c)
			closed := make(chan struct{})
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				defer close(closed)
				conn, err := websocket.Accept(w, r, nil)
				if err != nil {
					t.Error(err)
					return
				}
				defer conn.CloseNow()
				_, _, _ = conn.Read(r.Context())
				if test == "response_bytes" {
					for range 3 {
						if err := conn.Write(r.Context(), websocket.MessageBinary, make([]byte, 32768)); err != nil {
							return
						}
					}
				}
				_, _, _ = conn.Read(r.Context())
			}))
			defer upstream.Close()
			g := fixtureGateway(t, c, s, rewriteTransport(t, upstream.URL))
			done := make(chan struct{})
			gateway := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				defer close(done)
				g.ServeHTTP(w, r)
			}))
			defer gateway.Close()
			conn, ctx := dialAudio(t, gateway.URL)
			conn.SetReadLimit(c.Audio.MaxFrameBytes)
			if err := conn.Write(ctx, websocket.MessageBinary, initialAudioFrame()); err != nil {
				t.Fatal(err)
			}
			expected := "audio_session_timeout"
			if test == "response_bytes" {
				expected = "audio_response_size_limit"
				for range 2 {
					_, data, err := conn.Read(ctx)
					if err != nil || len(data) != 32768 {
						t.Fatalf("bounded response lost: %v", err)
					}
				}
			}
			_, data, err := conn.Read(ctx)
			if err != nil || !bytes.Contains(data, []byte(expected)) {
				t.Fatalf("missing limit error: %v", err)
			}
			for _, channel := range []<-chan struct{}{closed, done} {
				select {
				case <-channel:
				case <-ctx.Done():
					t.Fatal("limited relay did not release sockets")
				}
			}
		})
	}
}

// TestVolcanoClientCloseStopsUpstream checks user cancellation is forwarded and releases paid work.
func TestVolcanoClientCloseStopsUpstream(t *testing.T) {
	c := audioConfig(t)
	s := fixtureStore(t, c)
	ready := make(chan struct{})
	closed := make(chan error, 1)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.CloseNow()
		_, _, _ = conn.Read(r.Context())
		close(ready)
		_, _, err = conn.Read(r.Context())
		closed <- err
	}))
	defer upstream.Close()
	g := fixtureGateway(t, c, s, rewriteTransport(t, upstream.URL))
	gateway := httptest.NewServer(g)
	defer gateway.Close()
	conn, ctx := dialAudio(t, gateway.URL)
	if err := conn.Write(ctx, websocket.MessageBinary, initialAudioFrame()); err != nil {
		t.Fatal(err)
	}
	select {
	case <-ready:
	case <-ctx.Done():
		t.Fatal("upstream did not start")
	}
	_ = conn.Close(4002, "synthetic client cancellation")
	select {
	case err := <-closed:
		if websocket.CloseStatus(err) != 4002 {
			t.Fatalf("client close code lost: %v", err)
		}
	case <-ctx.Done():
		t.Fatal("client cancellation did not stop upstream")
	}
}

// TestVolcanoHandshakeDiagnostics omits potentially private HTTP error bodies and preserves status.
func TestVolcanoHandshakeDiagnostics(t *testing.T) {
	const sentinel = "PRIVATE-UPSTREAM-ERROR-BODY"
	c := audioConfig(t)
	s := fixtureStore(t, c)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, sentinel, http.StatusForbidden)
	}))
	defer upstream.Close()
	g := fixtureGateway(t, c, s, rewriteTransport(t, upstream.URL))
	var logs bytes.Buffer
	g.logs = &logs
	done := make(chan struct{})
	gateway := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer close(done)
		g.ServeHTTP(w, r)
	}))
	defer gateway.Close()
	conn, ctx := dialAudio(t, gateway.URL)
	if err := conn.Write(ctx, websocket.MessageBinary, initialAudioFrame()); err != nil {
		t.Fatal(err)
	}
	_, data, err := conn.Read(ctx)
	if err != nil || !bytes.Contains(data, []byte("audio_upstream_unavailable")) {
		t.Fatalf("missing handshake error: %v", err)
	}
	select {
	case <-done:
	case <-ctx.Done():
		t.Fatal("handshake handler did not drain")
	}
	if strings.Contains(logs.String(), sentinel) || !strings.Contains(logs.String(), `"upstream_http_status":403`) || !strings.Contains(logs.String(), `"stage":"upstream_handshake"`) {
		t.Fatal("handshake diagnostics leaked private data or omitted the status")
	}
}

// TestVolcanoCloseDuringConcurrentWrites catches a writer failure masking the reader's real close code.
func TestVolcanoCloseDuringConcurrentWrites(t *testing.T) {
	for _, peer := range []string{"upstream", "client"} {
		for attempt := range 8 {
			t.Run(peer+"_"+strconv.Itoa(attempt), func(t *testing.T) {
				c := audioConfig(t)
				s := fixtureStore(t, c)
				upstreamClosed := make(chan error, 1)
				upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					conn, err := websocket.Accept(w, r, nil)
					if err != nil {
						t.Error(err)
						return
					}
					defer conn.CloseNow()
					ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
					defer cancel()
					if _, _, err := conn.Read(ctx); err != nil {
						return
					}
					if peer == "upstream" {
						if _, _, err := conn.Read(ctx); err != nil {
							return
						}
						_ = conn.Close(4003, "synthetic upstream close")
						return
					}
					writerDone := make(chan struct{})
					go func() {
						defer close(writerDone)
						for range 128 {
							if conn.Write(ctx, websocket.MessageBinary, []byte("synthetic")) != nil {
								return
							}
						}
					}()
					_, _, err = conn.Read(ctx)
					upstreamClosed <- err
					<-writerDone
				}))
				defer upstream.Close()
				g := fixtureGateway(t, c, s, rewriteTransport(t, upstream.URL))
				gateway := httptest.NewServer(g)
				defer gateway.Close()
				conn, ctx := dialAudio(t, gateway.URL)
				if err := conn.Write(ctx, websocket.MessageBinary, initialAudioFrame()); err != nil {
					t.Fatal(err)
				}
				if peer == "client" {
					if _, _, err := conn.Read(ctx); err != nil {
						t.Fatal(err)
					}
					_ = conn.Close(4004, "synthetic client close")
					select {
					case err := <-upstreamClosed:
						if websocket.CloseStatus(err) != 4004 {
							t.Fatalf("client close masked by concurrent write: %v", err)
						}
					case <-ctx.Done():
						t.Fatal("upstream did not receive client close")
					}
					return
				}
				writerDone := make(chan struct{})
				go func() {
					defer close(writerDone)
					frame := volcanoFrame([]byte{0x11, 0x20, 0, 0}, make([]byte, 256))
					for range 128 {
						if conn.Write(ctx, websocket.MessageBinary, frame) != nil {
							return
						}
					}
				}()
				_, _, err := conn.Read(ctx)
				if websocket.CloseStatus(err) != 4003 {
					t.Errorf("upstream close masked by concurrent write: %v", err)
				}
				select {
				case <-writerDone:
				case <-ctx.Done():
					t.Fatal("client writer did not exit")
				}
			})
		}
	}
}
