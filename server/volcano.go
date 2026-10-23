package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/coder/websocket"
)

// loadAudioHeaders reads either supported credential form from one private JSON file.
func loadAudioHeaders(c AudioConfig) (http.Header, error) {
	info, err := os.Lstat(c.SecretsFile)
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0600 || info.Size() < 1 || info.Size() > 8192 {
		return nil, errors.New("audio credentials must be a regular 0600 JSON file of at most 8192 bytes")
	}
	f, err := openPrivateFile(c.SecretsFile)
	if err != nil {
		return nil, errors.New("cannot open audio credentials")
	}
	defer f.Close()
	current, err := f.Stat()
	if err != nil || !os.SameFile(info, current) {
		return nil, errors.New("audio credential file changed while opening")
	}
	var secrets struct {
		APIKey    string `json:"api_key"`
		AppKey    string `json:"app_key"`
		AccessKey string `json:"access_key"`
	}
	d := json.NewDecoder(io.LimitReader(f, 8193))
	d.DisallowUnknownFields()
	if d.Decode(&secrets) != nil || requireJSONEnd(d) != nil {
		return nil, errors.New("invalid audio credential JSON")
	}
	valid := func(s string) bool {
		return s != "" && len(s) <= 4096 && strings.IndexFunc(s, func(r rune) bool { return r < 33 || r > 126 }) < 0
	}
	headers := make(http.Header)
	if secrets.APIKey != "" {
		if !valid(secrets.APIKey) || secrets.AppKey != "" || secrets.AccessKey != "" {
			return nil, errors.New("use exactly one audio authentication mode")
		}
		headers.Set("X-Api-Key", secrets.APIKey)
	} else {
		if !valid(secrets.AppKey) || !valid(secrets.AccessKey) {
			return nil, errors.New("audio credentials require api_key or app_key plus access_key")
		}
		headers.Set("X-Api-App-Key", secrets.AppKey)
		headers.Set("X-Api-Access-Key", secrets.AccessKey)
	}
	headers.Set("X-Api-Resource-Id", c.ResourceID)
	return headers, nil
}

type VolcanoInit struct {
	User struct {
		UID string `json:"uid"`
	} `json:"user"`
	Audio struct {
		Format  string `json:"format"`
		Codec   string `json:"codec"`
		Rate    int    `json:"rate"`
		Bits    int    `json:"bits"`
		Channel int    `json:"channel"`
	} `json:"audio"`
	Request struct {
		ModelName            string `json:"model_name"`
		EnablePunc           *bool  `json:"enable_punc,omitempty"`
		EnableDDC            *bool  `json:"enable_ddc,omitempty"`
		EnableNonstream      *bool  `json:"enable_nonstream,omitempty"`
		ShowUtterances       *bool  `json:"show_utterances,omitempty"`
		ResultType           string `json:"result_type"`
		EndWindowSize        int    `json:"end_window_size"`
		ForceToSpeechTime    int    `json:"force_to_speech_time"`
		ContextHistoryLength int    `json:"context_history_length,omitempty"`
		Corpus               *struct {
			Context         string `json:"context,omitempty"`
			BoostingTableID string `json:"boosting_table_id,omitempty"`
		} `json:"corpus,omitempty"`
	} `json:"request"`
}

// validateVolcanoInit rebuilds the existing client's fixed PCM protocol without arbitrary fields.
func validateVolcanoInit(frame []byte, maximum int64) ([]byte, error) {
	if int64(len(frame)) > maximum || len(frame) < 8 || !bytes.Equal(frame[:4], []byte{0x11, 0x10, 0x10, 0}) || int(binary.BigEndian.Uint32(frame[4:8])) != len(frame)-8 {
		return nil, errors.New("invalid_initial_frame")
	}
	var init VolcanoInit
	d := json.NewDecoder(bytes.NewReader(frame[8:]))
	d.DisallowUnknownFields()
	if d.Decode(&init) != nil || requireJSONEnd(d) != nil {
		return nil, errors.New("invalid_initial_json")
	}
	if init.Audio.Format != "pcm" || init.Audio.Codec != "raw" || init.Audio.Rate != 16000 || init.Audio.Bits != 16 || init.Audio.Channel != 1 {
		return nil, errors.New("unsupported_audio_format")
	}
	if len(init.User.UID) > 256 || init.Request.ModelName != "bigmodel" || (init.Request.ResultType != "full" && init.Request.ResultType != "single") || init.Request.EndWindowSize < 0 || init.Request.EndWindowSize > 5000 || init.Request.ForceToSpeechTime != 0 || init.Request.ContextHistoryLength < 0 || init.Request.ContextHistoryLength > 100 {
		return nil, errors.New("unsupported_audio_configuration")
	}
	if init.Request.Corpus != nil {
		corpus := init.Request.Corpus
		if corpus.Context != "" && corpus.BoostingTableID != "" {
			return nil, errors.New("conflicting_audio_context")
		}
		if corpus.Context != "" && !json.Valid([]byte(corpus.Context)) {
			return nil, errors.New("invalid_audio_context")
		}
		if len(corpus.BoostingTableID) > 256 {
			return nil, errors.New("invalid_audio_context")
		}
	}
	payload, err := json.Marshal(init)
	if err != nil || int64(len(payload)+8) > maximum {
		return nil, errors.New("invalid_initial_json")
	}
	return volcanoFrame([]byte{0x11, 0x10, 0x10, 0}, payload), nil
}

type AudioFrames struct {
	Bytes    int64
	Ended    bool
	MaxBytes int64
}

// Accept counts uncompressed PCM bytes exactly, rejecting replay beyond the paid duration cap.
func (s *AudioFrames) Accept(frame []byte) error {
	if s.Ended || len(frame) < 8 || frame[0] != 0x11 || frame[2] != 0 || frame[3] != 0 || (frame[1] != 0x20 && frame[1] != 0x22) || int(binary.BigEndian.Uint32(frame[4:8])) != len(frame)-8 {
		return errors.New("invalid_audio_frame")
	}
	n := int64(len(frame) - 8)
	if frame[1] == 0x22 {
		if n != 0 {
			return errors.New("invalid_audio_end")
		}
		s.Ended = true
		return nil
	}
	if n < 2 || n%2 != 0 || n > s.MaxBytes-s.Bytes {
		return errors.New("audio_duration_limit")
	}
	s.Bytes += n
	return nil
}

// volcanoFrame encodes one uncompressed length-prefixed binary protocol message.
func volcanoFrame(header, payload []byte) []byte {
	frame := make([]byte, 8+len(payload))
	copy(frame, header)
	binary.BigEndian.PutUint32(frame[4:8], uint32(len(payload)))
	copy(frame[8:], payload)
	return frame
}

// volcanoErrorFrame makes a client-visible protocol error before closing a failed session.
func volcanoErrorFrame(code int, message string) []byte {
	payload, _ := json.Marshal(map[string]any{"code": code, "message": "MyType " + message})
	frame := make([]byte, 12+len(payload))
	copy(frame, []byte{0x11, 0xf0, 0x10, 0})
	binary.BigEndian.PutUint32(frame[4:8], uint32(code))
	binary.BigEndian.PutUint32(frame[8:12], uint32(len(payload)))
	copy(frame[12:], payload)
	return frame
}

// sendVolcanoError uses a bounded independent write so timeouts remain visible to the client.
func sendVolcanoError(conn *websocket.Conn, code int, message string) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_ = conn.Write(ctx, websocket.MessageBinary, volcanoErrorFrame(code, message))
}

// volcano authenticates and prepays a bounded session before opening the original vendor socket.
func (g *Gateway) volcano(w http.ResponseWriter, r *http.Request, hash string) {
	sessionStarted := time.Now()
	duration := time.Duration(g.config.Audio.MaxSessionSeconds) * time.Second
	expiry, _ := time.Parse(time.RFC3339, g.config.ExpireAt)
	if until := expiry.Sub(g.now()); until < duration {
		duration = until
	}
	deadline := sessionStarted.Add(duration)
	if r.Header.Get("Origin") != "" {
		writeAPIError(w, 403, "browser_origin_not_supported")
		return
	}
	if !strings.EqualFold(r.Header.Get("Upgrade"), "websocket") || r.Header.Get("Sec-WebSocket-Version") != "13" {
		writeAPIError(w, 400, "websocket_required")
		return
	}
	client, err := websocket.Accept(w, r, &websocket.AcceptOptions{CompressionMode: websocket.CompressionDisabled})
	if err != nil {
		return
	}
	defer client.CloseNow()
	client.SetReadLimit(g.config.Audio.MaxFrameBytes)
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	stopShutdown := context.AfterFunc(g.baseContext, func() {
		sendVolcanoError(client, 503, "service_stopping")
		cancel()
	})
	defer stopShutdown()
	initialDeadline := sessionStarted.Add(time.Duration(g.config.Audio.InitialTimeoutSeconds) * time.Second)
	if deadline.Before(initialDeadline) {
		initialDeadline = deadline
	}
	initialCtx, stopInitial := context.WithDeadline(ctx, initialDeadline)
	typ, first, err := client.Read(initialCtx)
	stopInitial()
	if err != nil {
		return
	}
	if typ != websocket.MessageBinary {
		sendVolcanoError(client, 400, "binary_audio_required")
		return
	}
	first, err = validateVolcanoInit(first, g.config.Audio.MaxInitialFrameBytes)
	if err != nil {
		sendVolcanoError(client, 400, err.Error())
		return
	}
	if err = g.store.Reserve(hash, g.config.Audio.SessionChargeMicroUSD, g.now()); err != nil {
		var api *APIError
		if errors.As(err, &api) {
			sendVolcanoError(client, api.Status, api.Code)
		} else {
			sendVolcanoError(client, 503, "accounting_unavailable")
		}
		return
	}
	timer := time.NewTimer(time.Until(deadline))
	defer timer.Stop()
	headers := g.audioHeaders.Clone()
	uuid := make([]byte, 16)
	if _, err = rand.Read(uuid); err != nil {
		sendVolcanoError(client, 503, "session_unavailable")
		return
	}
	uuid[6] = (uuid[6] & 0x0f) | 0x40
	uuid[8] = (uuid[8] & 0x3f) | 0x80
	hexID := hex.EncodeToString(uuid)
	headers.Set("X-Api-Connect-Id", hexID[:8]+"-"+hexID[8:12]+"-"+hexID[12:16]+"-"+hexID[16:20]+"-"+hexID[20:])
	dialDeadline := time.Now().Add(time.Duration(g.config.UpstreamTimeoutSeconds) * time.Second)
	if deadline.Before(dialDeadline) {
		dialDeadline = deadline
	}
	dialCtx, cancelDial := context.WithDeadline(ctx, dialDeadline)
	upstream, response, err := websocket.Dial(dialCtx, g.config.Audio.Endpoint, &websocket.DialOptions{HTTPClient: g.client, HTTPHeader: headers, CompressionMode: websocket.CompressionDisabled})
	cancelDial()
	if err != nil {
		if response != nil && response.Body != nil {
			response.Body.Close()
		}
		sendVolcanoError(client, 502, "audio_upstream_unavailable")
		return
	}
	defer upstream.CloseNow()
	upstream.SetReadLimit(g.config.Audio.MaxFrameBytes)
	initialWrite, stopWrite := context.WithDeadline(ctx, deadline)
	err = upstream.Write(initialWrite, websocket.MessageBinary, first)
	stopWrite()
	if err != nil {
		sendVolcanoError(client, 502, "audio_upstream_unavailable")
		return
	}
	results := make(chan audioResult, 2)
	go func() { results <- relayAudioInput(ctx, client, upstream, g.config.Audio) }()
	go func() { results <- relayAudioOutput(ctx, upstream, client, g.config.Audio) }()
	select {
	case result := <-results:
		if result.Code != 0 {
			sendVolcanoError(client, result.Code, result.Message)
		}
	case <-timer.C:
		sendVolcanoError(client, 408, "audio_session_timeout")
	case <-ctx.Done():
	}
	cancel()
	_ = client.CloseNow()
	_ = upstream.CloseNow()
}

type audioResult struct {
	Code    int
	Message string
}

// relayAudioInput enforces cumulative PCM duration and preserves the terminating audio frame.
func relayAudioInput(ctx context.Context, client, upstream *websocket.Conn, c AudioConfig) audioResult {
	frames := AudioFrames{MaxBytes: c.MaxSessionSeconds * 32000}
	for {
		typ, frame, err := client.Read(ctx)
		if err != nil {
			return audioResult{}
		}
		if typ != websocket.MessageBinary {
			return audioResult{400, "binary_audio_required"}
		}
		if err = frames.Accept(frame); err != nil {
			return audioResult{400, err.Error()}
		}
		if err = upstream.Write(ctx, websocket.MessageBinary, frame); err != nil {
			return audioResult{502, "audio_upstream_unavailable"}
		}
	}
}

// relayAudioOutput returns only after forwarding a final result or a visible protocol error.
func relayAudioOutput(ctx context.Context, upstream, client *websocket.Conn, c AudioConfig) audioResult {
	var received int64
	for {
		typ, frame, err := upstream.Read(ctx)
		if err != nil {
			return audioResult{502, "audio_upstream_incomplete"}
		}
		received += int64(len(frame))
		terminal, validationError := validateVolcanoOutput(frame, c.MaxFrameBytes)
		if typ != websocket.MessageBinary || validationError != nil || received > c.MaxSessionResponseBytes {
			return audioResult{502, "invalid_audio_upstream_frame"}
		}
		if err = client.Write(ctx, websocket.MessageBinary, frame); err != nil {
			return audioResult{}
		}
		if terminal {
			return audioResult{}
		}
	}
}

// validateVolcanoOutput checks lengths and bounded decompression before forwarding terminal frames.
func validateVolcanoOutput(frame []byte, maximum int64) (bool, error) {
	if len(frame) < 8 || int64(len(frame)) > maximum || frame[0] != 0x11 || frame[3] != 0 || frame[2]>>4 != 1 || frame[2]&0x0f > 1 {
		return false, errors.New("invalid_audio_upstream_frame")
	}
	kind, flags := frame[1]>>4, frame[1]&0x0f
	if kind != 0x9 && kind != 0xf {
		return false, errors.New("invalid_audio_upstream_frame")
	}
	offset := 4
	if kind == 0xf || flags == 1 || flags == 3 {
		offset += 4
	}
	if flags > 4 || len(frame) < offset+4 {
		return false, errors.New("invalid_audio_upstream_frame")
	}
	if kind == 0x9 && flags == 3 && int32(binary.BigEndian.Uint32(frame[4:8])) >= 0 {
		return false, errors.New("invalid_audio_upstream_sequence")
	}
	if kind == 0xf && (flags != 0 || binary.BigEndian.Uint32(frame[4:8]) == 0) {
		return false, errors.New("missing_audio_final")
	}
	n := int(binary.BigEndian.Uint32(frame[offset : offset+4]))
	offset += 4
	if n != len(frame)-offset || n == 0 {
		return false, errors.New("invalid_audio_upstream_frame")
	}
	payload := frame[offset:]
	if frame[2]&0x0f == 1 {
		reader, err := gzip.NewReader(bytes.NewReader(payload))
		if err != nil {
			return false, errors.New("invalid_audio_upstream_compression")
		}
		payload, err = io.ReadAll(io.LimitReader(reader, maximum+1))
		_ = reader.Close()
		if err != nil || int64(len(payload)) > maximum {
			return false, errors.New("audio_response_too_large")
		}
	}
	if kind == 0xf {
		if !utf8.Valid(payload) || len(bytes.TrimSpace(payload)) == 0 {
			return false, errors.New("unreadable_audio_error")
		}
		// A readable vendor error remains unchanged; an empty session-complete marker never becomes success.
		return true, nil
	}
	var object map[string]json.RawMessage
	if json.Unmarshal(payload, &object) != nil || object == nil {
		return false, errors.New("invalid_audio_upstream_json")
	}
	if flags == 2 || flags == 3 || flags == 4 {
		var result map[string]json.RawMessage
		var text string
		if raw, ok := object["result"]; ok && json.Unmarshal(raw, &result) == nil && result != nil {
			return true, nil
		}
		if raw, ok := object["text"]; ok && json.Unmarshal(raw, &text) == nil {
			return true, nil
		}
		return false, errors.New("missing_audio_final")
	}
	return false, nil
}
