package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"strings"
	"time"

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

// validateVolcanoInit checks the prepaid PCM format without rewriting client bytes.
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
	// Struct decoding folds case; raw forwarding must not let the vendor see a different PCM rate.
	if !uniqueVolcanoInitKeys(json.NewDecoder(bytes.NewReader(frame[8:]))) {
		return nil, errors.New("ambiguous_initial_json")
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
	return frame, nil
}

// uniqueVolcanoInitKeys rejects duplicate and case-folded keys in the schema-checked initialization.
//
// Args:
//
//	decoder: JSON already validated against VolcanoInit, which contains only objects and scalars.
//
// Returns:
//
//	Whether every key has one unambiguous ASCII spelling for both parsers.
func uniqueVolcanoInitKeys(decoder *json.Decoder) bool {
	token, err := decoder.Token()
	if err != nil {
		return false
	}
	if token != json.Delim('{') {
		return true
	}
	seen := make(map[string]bool)
	for decoder.More() {
		token, err = decoder.Token()
		key, ok := token.(string)
		invalidKey := strings.IndexFunc(key, func(r rune) bool {
			return !((r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '_')
		}) != -1
		if err != nil || !ok || seen[key] || invalidKey {
			return false
		}
		seen[key] = true
		if !uniqueVolcanoInitKeys(decoder) {
			return false
		}
	}
	token, err = decoder.Token()
	return err == nil && token == json.Delim('}')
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
	diagnostic := audioDiagnostic{Event: "audio_relay", Stage: "client_handshake", Reason: "handshake_rejected"}
	defer func() {
		diagnostic.DurationMS = time.Since(sessionStarted).Milliseconds()
		g.logAudio(diagnostic)
	}()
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
	diagnostic.Stage = "client_init"
	typ, first, err := client.Read(initialCtx)
	stopInitial()
	if err != nil {
		diagnostic.Reason = audioTransportReason(err)
		return
	}
	if typ != websocket.MessageBinary {
		diagnostic.Reason = "binary_audio_required"
		sendVolcanoError(client, 400, "binary_audio_required")
		return
	}
	first, err = validateVolcanoInit(first, g.config.Audio.MaxInitialFrameBytes)
	if err != nil {
		diagnostic.Reason = err.Error() // Local fixed error codes only; never a vendor error.
		sendVolcanoError(client, 400, err.Error())
		return
	}
	if err = g.store.Reserve(hash, g.config.Audio.SessionChargeMicroUSD, g.now()); err != nil {
		diagnostic.Stage, diagnostic.Reason = "quota", "reservation_failed"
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
		diagnostic.Stage, diagnostic.Reason = "upstream_handshake", "session_unavailable"
		sendVolcanoError(client, 503, "session_unavailable")
		return
	}
	uuid[6] = (uuid[6] & 0x0f) | 0x40
	uuid[8] = (uuid[8] & 0x3f) | 0x80
	hexID := hex.EncodeToString(uuid)
	diagnostic.SessionID = hexID
	headers.Set("X-Api-Connect-Id", hexID[:8]+"-"+hexID[8:12]+"-"+hexID[12:16]+"-"+hexID[16:20]+"-"+hexID[20:])
	dialDeadline := time.Now().Add(time.Duration(g.config.UpstreamTimeoutSeconds) * time.Second)
	if deadline.Before(dialDeadline) {
		dialDeadline = deadline
	}
	dialCtx, cancelDial := context.WithDeadline(ctx, dialDeadline)
	diagnostic.Stage = "upstream_handshake"
	upstream, response, err := websocket.Dial(dialCtx, g.config.Audio.Endpoint, &websocket.DialOptions{HTTPClient: g.client, HTTPHeader: headers, CompressionMode: websocket.CompressionDisabled})
	cancelDial()
	if response != nil {
		diagnostic.UpstreamHTTPStatus = response.StatusCode
	}
	if err != nil {
		diagnostic.Reason = audioTransportReason(err)
		if response != nil && response.Body != nil {
			response.Body.Close()
		}
		sendVolcanoError(client, 502, "audio_upstream_unavailable")
		return
	}
	defer upstream.CloseNow()
	upstream.SetReadLimit(g.config.Audio.MaxFrameBytes)
	initialWrite, stopWrite := context.WithDeadline(ctx, deadline)
	diagnostic.Stage = "upstream_init"
	err = upstream.Write(initialWrite, websocket.MessageBinary, first)
	stopWrite()
	if err != nil {
		diagnostic.Reason = audioTransportReason(err)
		sendVolcanoError(client, 502, "audio_upstream_unavailable")
		return
	}
	results := make(chan audioResult, 2)
	go func() { results <- relayAudioInput(ctx, client, upstream, g.config.Audio) }()
	go func() { results <- relayAudioOutput(ctx, upstream, client, g.config.Audio) }()
	completed := make([]audioResult, 0, 2)
	diagnostic.Stage = "relay"
relay:
	for {
		select {
		case result := <-results:
			completed = append(completed, result)
			// A failed write can race the same socket's reader receiving its real close frame.
			if result.ReadPending && len(completed) == 1 {
				continue
			}
			if len(completed) == 2 && result.Close == nil {
				result = completed[0]
			}
			diagnostic.Reason = result.Stats.Reason
			if result.Code != 0 {
				sendVolcanoError(client, result.Code, result.Message)
			}
			if result.Close != nil {
				peer := client
				if result.Peer == "client" {
					peer = upstream
				}
				// Propagate a real close before cancelling reads: cancellation closes the socket.
				stopClose := time.AfterFunc(time.Until(deadline), cancel)
				_ = peer.Close(result.Close.Code, result.Close.Reason)
				stopClose.Stop()
			}
			break relay
		case <-timer.C:
			diagnostic.Reason = "audio_session_timeout"
			sendVolcanoError(client, 408, "audio_session_timeout")
			break relay
		case <-ctx.Done():
			diagnostic.Reason = "cancelled"
			if g.baseContext.Err() != nil {
				diagnostic.Reason = "service_stopping"
			}
			break relay
		}
	}
	cancel()
	_ = client.CloseNow()
	_ = upstream.CloseNow()
	for len(completed) < 2 {
		completed = append(completed, <-results)
	}
	for _, result := range completed {
		if result.Direction == "input" {
			diagnostic.Input = result.Stats
		} else {
			diagnostic.Output = result.Stats
		}
	}
}

type audioResult struct {
	Code        int
	Message     string
	Direction   string
	Peer        string
	Close       *websocket.CloseError
	ReadPending bool
	Stats       audioTransferStats
}

// relayAudioInput forwards PCM messages, retaining the cumulative prepaid duration limit.
//
// Args:
//
//	ctx: Session cancellation shared by the two relay directions.
//	client, upstream: Established sockets; credentials are set during the handshake.
//	c: Configured limits for this session.
//
// Returns:
//
//	Transfer counters and the transport event that stopped this direction.
func relayAudioInput(ctx context.Context, client, upstream *websocket.Conn, c AudioConfig) (result audioResult) {
	result.Direction = "input"
	frames := AudioFrames{MaxBytes: c.MaxSessionSeconds * 32000}
	for {
		typ, frame, err := client.Read(ctx)
		if err != nil {
			return result.stopped(err, "client", "read")
		}
		if typ != websocket.MessageBinary {
			return result.rejected(400, "binary_audio_required")
		}
		if err = frames.Accept(frame); err != nil {
			return result.rejected(400, err.Error())
		}
		if err = upstream.Write(ctx, websocket.MessageBinary, frame); err != nil {
			return result.stopped(err, "upstream", "write")
		}
		result.Stats.Frames++
		result.Stats.Bytes += int64(len(frame))
	}
}

// relayAudioOutput preserves vendor message types and bytes without interpreting their contents.
//
// Args:
//
//	ctx: Session cancellation shared by the two relay directions.
//	upstream, client: Established sockets for reading and forwarding messages.
//	c: Configured wire-size limits; payloads are never decoded or decompressed.
//
// Returns:
//
//	Transfer counters and the transport event that stopped this direction.
func relayAudioOutput(ctx context.Context, upstream, client *websocket.Conn, c AudioConfig) (result audioResult) {
	result.Direction = "output"
	var received int64
	for {
		typ, frame, err := upstream.Read(ctx)
		if err != nil {
			return result.stopped(err, "upstream", "read")
		}
		received += int64(len(frame))
		if int64(len(frame)) > c.MaxFrameBytes || received > c.MaxSessionResponseBytes {
			return result.rejected(502, "audio_response_size_limit")
		}
		if err = client.Write(ctx, typ, frame); err != nil {
			return result.stopped(err, "client", "write")
		}
		result.Stats.Frames++
		result.Stats.Bytes += int64(len(frame))
	}
}

// stopped classifies a transport failure without retaining its raw text in diagnostics.
func (result audioResult) stopped(err error, peer, operation string) audioResult {
	result.Peer = peer
	result.Stats.Stage = peer + "_" + operation
	result.Stats.Reason = audioTransportReason(err)
	result.ReadPending = operation == "write" && errors.Is(err, net.ErrClosed)
	var closeError websocket.CloseError
	if errors.As(err, &closeError) {
		result.Close = &closeError
		result.Stats.CloseCode = int(closeError.Code)
	} else if peer == "upstream" && !errors.Is(err, context.Canceled) {
		result.Code, result.Message = 502, "audio_upstream_incomplete"
	}
	return result
}

// rejected reports a fixed gateway limit code, preserving the direction's counters.
func (result audioResult) rejected(code int, message string) audioResult {
	result.Code, result.Message = code, message
	result.Stats.Stage, result.Stats.Reason = "limit", message
	return result
}
