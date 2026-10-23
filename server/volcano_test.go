package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
)

// audioConfig enables synthetic Volcano credentials and a conservatively prepaid test session.
func audioConfig(t *testing.T) Config {
	t.Helper()
	c := fixtureConfig(t)
	c.Audio.Enabled, c.Audio.ProviderVerified = true, true
	c.Audio.PricePerHourMicroUSD = 300000
	c.Audio.SessionChargeMicroUSD = 10000
	c.Audio.SecretsFile = filepath.Join(t.TempDir(), "volcano.json")
	if err := os.WriteFile(c.Audio.SecretsFile, []byte(`{"api_key":"synthetic-volcano-key"}`), 0600); err != nil {
		t.Fatal(err)
	}
	return c
}

// initialAudioFrame matches the pure client's uncompressed full-request wire shape.
func initialAudioFrame() []byte {
	return volcanoFrame([]byte{0x11, 0x10, 0x10, 0}, []byte(`{"user":{"uid":"test"},"audio":{"format":"pcm","codec":"raw","rate":16000,"bits":16,"channel":1},"request":{"model_name":"bigmodel","enable_punc":true,"enable_ddc":true,"enable_nonstream":true,"show_utterances":true,"result_type":"full","end_window_size":3000,"force_to_speech_time":0}}`))
}

// serverAudioFrame encodes a synthetic response with the optional signed sequence field.
func serverAudioFrame(flags byte, sequence int32, payload string) []byte {
	frame := volcanoFrame([]byte{0x11, 0x90 | flags, 0x10, 0}, []byte(payload))
	if flags == 1 || flags == 3 {
		withSequence := make([]byte, len(frame)+4)
		copy(withSequence, frame[:4])
		binary.BigEndian.PutUint32(withSequence[4:8], uint32(sequence))
		copy(withSequence[8:], frame[4:])
		return withSequence
	}
	return frame
}

// TestVolcanoTerminalFlags validates documented final flags without accepting malformed completion.
func TestVolcanoTerminalFlags(t *testing.T) {
	const result = `{"result":{"text":"hello"}}`
	for _, tc := range []struct {
		name     string
		flags    byte
		sequence int32
		payload  string
		terminal bool
		invalid  bool
	}{
		{"no_sequence_partial", 0, 0, result, false, false},
		{"positive_sequence_partial", 1, 2, result, false, false},
		{"no_sequence_last", 2, 0, result, true, false},
		{"negative_sequence_last", 3, -3, result, true, false},
		{"async_final", 4, 0, result, true, false},
		{"zero_sequence_last", 3, 0, result, false, true},
		{"positive_sequence_last", 3, 3, result, false, true},
		{"missing_result_no_sequence", 2, 0, `{}`, false, true},
		{"missing_result_negative_sequence", 3, -3, `{}`, false, true},
		{"invalid_json_last", 3, -3, `{"result":`, false, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			terminal, err := validateVolcanoOutput(serverAudioFrame(tc.flags, tc.sequence, tc.payload), 65536)
			if (err != nil) != tc.invalid || terminal != tc.terminal {
				t.Fatalf("terminal=%v error=%v", terminal, err)
			}
		})
	}
	valid := serverAudioFrame(3, -3, result)
	for _, frame := range [][]byte{valid[:7], valid[:len(valid)-1], append(bytes.Clone(valid), 0)} {
		if terminal, err := validateVolcanoOutput(frame, 65536); err == nil || terminal {
			t.Fatal("malformed final frame accepted")
		}
	}
}

// TestVolcanoDocumentedFinalClosesCleanly replays partials and a final packet without a synthetic error.
func TestVolcanoDocumentedFinalClosesCleanly(t *testing.T) {
	for _, flags := range []byte{2, 3} {
		t.Run(map[byte]string{2: "without_sequence", 3: "negative_sequence"}[flags], func(t *testing.T) {
			c := audioConfig(t)
			s := fixtureStore(t, c)
			frames := [][]byte{
				serverAudioFrame(0, 0, `{"audio_info":{"duration":0}}`),
				serverAudioFrame(1, 1, `{"result":{"text":"hel"}}`),
				serverAudioFrame(1, 2, `{"result":{"text":"hello"}}`),
				serverAudioFrame(flags, -3, `{"result":{"text":"hello."}}`),
			}
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				conn, err := websocket.Accept(w, r, nil)
				if err != nil {
					t.Error(err)
					return
				}
				defer conn.CloseNow()
				for range 2 {
					if _, _, err = conn.Read(r.Context()); err != nil {
						t.Error(err)
						return
					}
				}
				for _, frame := range frames {
					if err = conn.Write(r.Context(), websocket.MessageBinary, frame); err != nil {
						t.Error(err)
						return
					}
				}
			}))
			defer upstream.Close()
			g := fixtureGateway(t, c, s, rewriteTransport(t, upstream.URL))
			gateway := httptest.NewServer(g)
			defer gateway.Close()
			conn, ctx := dialAudio(t, gateway.URL)
			for _, frame := range [][]byte{initialAudioFrame(), volcanoFrame([]byte{0x11, 0x22, 0, 0}, nil)} {
				if err := conn.Write(ctx, websocket.MessageBinary, frame); err != nil {
					t.Fatal(err)
				}
			}
			for _, expected := range frames {
				typ, actual, err := conn.Read(ctx)
				if err != nil || typ != websocket.MessageBinary || !bytes.Equal(actual, expected) {
					t.Fatalf("response frame was changed or lost: %v", err)
				}
			}
			if _, frame, err := conn.Read(ctx); err == nil {
				t.Fatalf("unexpected frame after final packet: %x", frame[:min(4, len(frame))])
			}
		})
	}
}

// TestAudioFrameAccounting rejects compressed, mis-sized, repeated, and over-duration input.
func TestAudioFrameAccounting(t *testing.T) {
	if _, err := validateVolcanoInit(initialAudioFrame(), 16384); err != nil {
		t.Fatal(err)
	}
	compressed := initialAudioFrame()
	compressed[2] = 0x11
	if _, err := validateVolcanoInit(compressed, 16384); err == nil {
		t.Fatal("compressed init accepted")
	}
	wrongRate := bytes.Replace(initialAudioFrame()[8:], []byte(`"rate":16000`), []byte(`"rate":48000`), 1)
	if _, err := validateVolcanoInit(volcanoFrame([]byte{0x11, 0x10, 0x10, 0}, wrongRate), 16384); err == nil {
		t.Fatal("unpriced sample rate accepted")
	}
	s := AudioFrames{MaxBytes: 32000}
	part := volcanoFrame([]byte{0x11, 0x20, 0, 0}, make([]byte, 6400))
	for i := 0; i < 5; i++ {
		if err := s.Accept(part); err != nil {
			t.Fatal(err)
		}
	}
	if s.Bytes != 32000 {
		t.Fatal("packet-level rounding changed cumulative PCM accounting")
	}
	if err := s.Accept(part); err == nil {
		t.Fatal("fast replay bypassed duration limit")
	}
	if err := s.Accept(volcanoFrame([]byte{0x11, 0x22, 0, 0}, nil)); err != nil {
		t.Fatal(err)
	}
	if err := s.Accept(part); err == nil {
		t.Fatal("audio after final marker accepted")
	}
	for _, frame := range [][]byte{initialAudioFrame(), {0x11, 0x20, 1, 0, 0, 0, 0, 0}, {0x11, 0x20, 0, 0, 0, 0, 0, 4, 1, 2}, volcanoFrame([]byte{0x11, 0x20, 0, 0}, []byte{1})} {
		fresh := AudioFrames{MaxBytes: 32000}
		if fresh.Accept(frame) == nil {
			t.Fatal("malformed audio frame accepted")
		}
	}
}

// dialAudio uses only a local httptest server and synthetic user authorization.
func dialAudio(t *testing.T, server string) (*websocket.Conn, context.Context) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	t.Cleanup(cancel)
	headers := make(http.Header)
	headers.Set("Authorization", "Bearer "+testToken)
	headers.Set("X-Api-Key", "must-not-forward")
	conn, response, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(server, "http")+"/v1/asr/volcano", &websocket.DialOptions{HTTPHeader: headers})
	if err != nil {
		if response != nil {
			t.Fatalf("gateway handshake status=%d", response.StatusCode)
		}
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.CloseNow() })
	return conn, ctx
}

// TestVolcanoProxyPreservesFinalAndServerCredentials verifies real message-preserving duplex relay.
func TestVolcanoProxyPreservesFinalAndServerCredentials(t *testing.T) {
	c := audioConfig(t)
	s := fixtureStore(t, c)
	var calls atomic.Int32
	final := volcanoFrame([]byte{0x11, 0x94, 0x10, 0}, []byte(`{"result":{"text":"hello"}}`))
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		if r.Header.Get("X-Api-Key") != "synthetic-volcano-key" || r.Header.Get("Authorization") != "" || r.Header.Get("X-Api-Resource-Id") != "volc.seedasr.sauc.duration" || r.Header.Get("X-Api-Connect-Id") == "" {
			t.Error("vendor credentials or identity headers were not server-controlled")
		}
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			t.Error(err)
			return
		}
		defer conn.CloseNow()
		ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
		defer cancel()
		typ, first, err := conn.Read(ctx)
		if err != nil || typ != websocket.MessageBinary {
			t.Error("initial frame missing")
			return
		}
		if _, err := validateVolcanoInit(first, c.Audio.MaxInitialFrameBytes); err != nil {
			t.Error(err)
			return
		}
		_, audio, err := conn.Read(ctx)
		if err != nil || len(audio) != 6408 {
			t.Error("PCM frame was not forwarded intact")
			return
		}
		_, end, err := conn.Read(ctx)
		if err != nil || !bytes.Equal(end, []byte{0x11, 0x22, 0, 0, 0, 0, 0, 0}) {
			t.Error("terminal audio frame was not forwarded")
			return
		}
		if err = conn.Write(ctx, websocket.MessageBinary, final); err != nil {
			t.Error(err)
		}
	}))
	defer upstream.Close()
	g := fixtureGateway(t, c, s, rewriteTransport(t, upstream.URL))
	gateway := httptest.NewServer(g)
	defer gateway.Close()
	conn, ctx := dialAudio(t, gateway.URL)
	for _, frame := range [][]byte{initialAudioFrame(), volcanoFrame([]byte{0x11, 0x20, 0, 0}, make([]byte, 6400)), volcanoFrame([]byte{0x11, 0x22, 0, 0}, nil)} {
		if err := conn.Write(ctx, websocket.MessageBinary, frame); err != nil {
			t.Fatal(err)
		}
	}
	typ, result, err := conn.Read(ctx)
	if err != nil || typ != websocket.MessageBinary || !bytes.Equal(result, final) {
		t.Fatalf("final frame was not relayed: %v", err)
	}
	if calls.Load() != 1 {
		t.Fatal("unexpected upstream connection count")
	}
	s.mu.Lock()
	reserved := s.state.ReservedMicroUSD
	s.mu.Unlock()
	if reserved != c.Audio.SessionChargeMicroUSD {
		t.Fatal("session did not reserve its full worst-case price")
	}
}

// TestVolcanoIncompleteProducesProtocolError prevents normal-close behavior hiding upstream failures.
func TestVolcanoIncompleteProducesProtocolError(t *testing.T) {
	c := audioConfig(t)
	s := fixtureStore(t, c)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		_, _, _ = conn.Read(r.Context())
		_ = conn.CloseNow()
	}))
	defer upstream.Close()
	g := fixtureGateway(t, c, s, rewriteTransport(t, upstream.URL))
	gateway := httptest.NewServer(g)
	defer gateway.Close()
	conn, ctx := dialAudio(t, gateway.URL)
	if err := conn.Write(ctx, websocket.MessageBinary, initialAudioFrame()); err != nil {
		t.Fatal(err)
	}
	_, frame, err := conn.Read(ctx)
	if err != nil || len(frame) < 12 || frame[1] != 0xf0 || binary.BigEndian.Uint32(frame[4:8]) != 502 || !bytes.Contains(frame, []byte("audio_upstream_incomplete")) {
		t.Fatalf("missing explicit audio failure: %v", err)
	}
}

// TestVolcanoRejectsBeforePaidUpstream checks compressed init cannot cause a billed vendor connection.
func TestVolcanoRejectsBeforePaidUpstream(t *testing.T) {
	c := audioConfig(t)
	s := fixtureStore(t, c)
	var calls atomic.Int32
	g := fixtureGateway(t, c, s, roundTripFunc(func(*http.Request) (*http.Response, error) { calls.Add(1); return nil, context.Canceled }))
	gateway := httptest.NewServer(g)
	defer gateway.Close()
	conn, ctx := dialAudio(t, gateway.URL)
	frame := initialAudioFrame()
	frame[2] = 0x11
	if err := conn.Write(ctx, websocket.MessageBinary, frame); err != nil {
		t.Fatal(err)
	}
	_, errorFrame, err := conn.Read(ctx)
	if err != nil || len(errorFrame) < 12 || errorFrame[1] != 0xf0 {
		t.Fatalf("missing invalid-frame error: %v", err)
	}
	if calls.Load() != 0 || s.state.ReservedMicroUSD != 0 {
		t.Fatal("invalid init caused billed work")
	}
}

// TestAudioSecretModes rejects mixed modes and never treats client credentials as server configuration.
func TestAudioSecretModes(t *testing.T) {
	c := audioConfig(t)
	for _, contents := range []string{`{"api_key":"a","app_key":"b","access_key":"c"}`, `{"app_key":"b"}`, `{"api_key":"a","endpoint":"https://attacker.example"}`} {
		if err := os.WriteFile(c.Audio.SecretsFile, []byte(contents), 0600); err != nil {
			t.Fatal(err)
		}
		if _, err := loadAudioHeaders(c.Audio); err == nil {
			t.Fatal("invalid server credential shape accepted")
		}
	}
	if err := os.WriteFile(c.Audio.SecretsFile, []byte(`{"app_key":"b","access_key":"c"}`), 0600); err != nil {
		t.Fatal(err)
	}
	headers, err := loadAudioHeaders(c.Audio)
	if err != nil || headers.Get("X-Api-App-Key") != "b" || headers.Get("X-Api-Access-Key") != "c" {
		t.Fatal("legacy server credential pair rejected")
	}
	var decoded map[string]any
	if err := json.Unmarshal(volcanoErrorFrame(429, "quota_exhausted")[12:], &decoded); err != nil || decoded["code"] != float64(429) {
		t.Fatal("client error frame JSON contract changed")
	}
}

// TestVolcanoSurvivesDialTimeout proves the handshake timeout does not cap an established socket.
func TestVolcanoSurvivesDialTimeout(t *testing.T) {
	c := audioConfig(t)
	s := fixtureStore(t, c)
	final := volcanoFrame([]byte{0x11, 0x94, 0x10, 0}, []byte(`{"result":{"text":"delayed"}}`))
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer conn.CloseNow()
		if _, _, err = conn.Read(r.Context()); err != nil {
			t.Error(err)
			return
		}
		timer := time.NewTimer(300 * time.Millisecond)
		defer timer.Stop()
		<-timer.C
		if err = conn.Write(r.Context(), websocket.MessageBinary, final); err != nil {
			t.Error(err)
		}
	}))
	defer upstream.Close()
	g := fixtureGateway(t, c, s, rewriteTransport(t, upstream.URL))
	g.client.Timeout = 100 * time.Millisecond
	gateway := httptest.NewServer(g)
	defer gateway.Close()
	conn, ctx := dialAudio(t, gateway.URL)
	if err := conn.Write(ctx, websocket.MessageBinary, initialAudioFrame()); err != nil {
		t.Fatal(err)
	}
	_, frame, err := conn.Read(ctx)
	if err != nil || !bytes.Equal(frame, final) {
		t.Fatalf("handshake timeout killed established connection: %v", err)
	}
}

// TestVolcanoBareCompletionIsError covers the Swift client's otherwise-silent 0xF close path.
func TestVolcanoBareCompletionIsError(t *testing.T) {
	c := audioConfig(t)
	s := fixtureStore(t, c)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer conn.CloseNow()
		_, _, _ = conn.Read(r.Context())
		_ = conn.Write(r.Context(), websocket.MessageBinary, []byte{0x11, 0xf0, 0x10, 0})
	}))
	defer upstream.Close()
	g := fixtureGateway(t, c, s, rewriteTransport(t, upstream.URL))
	gateway := httptest.NewServer(g)
	defer gateway.Close()
	conn, ctx := dialAudio(t, gateway.URL)
	if err := conn.Write(ctx, websocket.MessageBinary, initialAudioFrame()); err != nil {
		t.Fatal(err)
	}
	_, frame, err := conn.Read(ctx)
	if err != nil || len(frame) < 12 || frame[1] != 0xf0 || binary.BigEndian.Uint32(frame[4:8]) != 502 || !bytes.Contains(frame, []byte("invalid_audio_upstream_frame")) {
		t.Fatalf("bare completion became silent success: %v", err)
	}
}

// TestVolcanoShutdownReportsFailure waits for handler teardown and an explicit client error.
func TestVolcanoShutdownReportsFailure(t *testing.T) {
	c := audioConfig(t)
	s := fixtureStore(t, c)
	started := make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer conn.CloseNow()
		_, _, _ = conn.Read(r.Context())
		close(started)
		_, _, _ = conn.Read(r.Context())
	}))
	defer upstream.Close()
	g := fixtureGateway(t, c, s, rewriteTransport(t, upstream.URL))
	gateway := httptest.NewServer(g)
	defer gateway.Close()
	conn, ctx := dialAudio(t, gateway.URL)
	if err := conn.Write(ctx, websocket.MessageBinary, initialAudioFrame()); err != nil {
		t.Fatal(err)
	}
	<-started
	g.shutdown()
	_, frame, err := conn.Read(ctx)
	if err != nil || !bytes.Contains(frame, []byte("service_stopping")) {
		t.Fatalf("shutdown silently truncated an audio session: %v", err)
	}
	joined := make(chan struct{})
	go func() { g.requests.Wait(); close(joined) }()
	select {
	case <-joined:
	case <-time.After(time.Second):
		t.Fatal("shutdown did not drain WebSocket handler")
	}
}
