package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"

	"github.com/coder/websocket"
)

// audioTransferStats contains only counters and fixed transport classifications.
type audioTransferStats struct {
	Frames    int64  `json:"frames"`
	Bytes     int64  `json:"bytes"`
	Stage     string `json:"stage"`
	Reason    string `json:"reason"`
	CloseCode int    `json:"close_code,omitempty"`
}

// audioDiagnostic deliberately has no payload, header, credential, or raw error fields.
type audioDiagnostic struct {
	Event              string             `json:"event"`
	SessionID          string             `json:"session_id,omitempty"`
	Stage              string             `json:"stage"`
	Reason             string             `json:"reason"`
	DurationMS         int64              `json:"duration_ms"`
	UpstreamHTTPStatus int                `json:"upstream_http_status,omitempty"`
	Input              audioTransferStats `json:"input"`
	Output             audioTransferStats `json:"output"`
}

// audioTransportReason returns a fixed code; error strings may contain private vendor data.
func audioTransportReason(err error) string {
	if websocket.CloseStatus(err) != -1 {
		return "peer_closed"
	}
	if errors.Is(err, context.Canceled) {
		return "cancelled"
	}
	var networkError net.Error
	if errors.Is(err, context.DeadlineExceeded) || (errors.As(err, &networkError) && networkError.Timeout()) {
		return "timeout"
	}
	return "transport_error"
}

// logAudio writes one bounded metadata-only event through the shared logging lock.
//
// Args:
//
//	diagnostic: Counters and fixed event codes; never a provider response or user data.
func (g *Gateway) logAudio(diagnostic audioDiagnostic) {
	data, err := json.Marshal(diagnostic)
	if err != nil {
		g.logf("audio_diagnostic_encoding_failed\n")
		return
	}
	g.logf("%s\n", data)
}
