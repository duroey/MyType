package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"
)

type ChatMessage struct {
	Role    string `json:"role"`
	Content string `json:"content"`
}
type StreamOptions struct {
	IncludeUsage bool `json:"include_usage"`
}
type ThinkingOptions struct {
	Type string `json:"type"`
}
type ChatRequest struct {
	Model               string           `json:"model"`
	Messages            []ChatMessage    `json:"messages"`
	Stream              bool             `json:"stream"`
	StreamOptions       *StreamOptions   `json:"stream_options,omitempty"`
	MaxTokens           *int64           `json:"max_tokens,omitempty"`
	MaxCompletionTokens *int64           `json:"max_completion_tokens,omitempty"`
	Thinking            *ThinkingOptions `json:"thinking,omitempty"`
}

type ChatUsage struct {
	PromptTokens     int64 `json:"prompt_tokens"`
	CompletionTokens int64 `json:"completion_tokens"`
	TotalTokens      int64 `json:"total_tokens"`
}

type StreamChoice struct {
	Index int `json:"index"`
	Delta struct {
		Role      string          `json:"role,omitempty"`
		Content   string          `json:"content,omitempty"`
		ToolCalls json.RawMessage `json:"tool_calls,omitempty"`
	} `json:"delta"`
	FinishReason *string `json:"finish_reason,omitempty"`
}
type StreamChunk struct {
	Choices []StreamChoice  `json:"choices"`
	Usage   *ChatUsage      `json:"usage,omitempty"`
	Error   json.RawMessage `json:"error,omitempty"`
}

// chat validates the body, reserves worst-case cost, and sends only rebuilt allowed fields.
func (g *Gateway) chat(w http.ResponseWriter, r *http.Request, hash string) {
	media, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || media != "application/json" || (r.Header.Get("Content-Encoding") != "" && r.Header.Get("Content-Encoding") != "identity") {
		writeAPIError(w, 415, "json_required")
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, g.config.MaxJSONBodyBytes)
	d := json.NewDecoder(r.Body)
	d.DisallowUnknownFields()
	var input ChatRequest
	if err = d.Decode(&input); err != nil {
		writeBodyError(w, err)
		return
	}
	if err = requireJSONEnd(d); err != nil {
		writeBodyError(w, err)
		return
	}
	upstreamBody, err := g.prepareChat(input)
	if err != nil {
		writeAPIError(w, 400, "invalid_chat_request")
		return
	}
	if err = g.store.Reserve(hash, g.config.Chat.RequestChargeMicroUSD, g.now()); err != nil {
		writeError(w, err)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), time.Duration(g.config.UpstreamTimeoutSeconds)*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, g.config.Chat.Endpoint, bytes.NewReader(upstreamBody))
	if err != nil {
		writeAPIError(w, 503, "provider_not_configured")
		return
	}
	req.Header.Set("Authorization", "Bearer "+g.chatKey)
	req.Header.Set("Content-Type", "application/json")
	resp, err := g.client.Do(req)
	if err != nil {
		if ctx.Err() != nil {
			writeAPIError(w, 504, "upstream_timeout")
		} else {
			writeAPIError(w, 502, "upstream_unavailable")
		}
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		writeAPIError(w, 502, "upstream_rejected_request")
		return
	}
	if input.Stream {
		g.streamChat(w, resp)
		return
	}
	g.jsonChat(w, resp)
}

// prepareChat excludes arbitrary URLs, headers, tools, and client-controlled accounting fields.
func (g *Gateway) prepareChat(input ChatRequest) ([]byte, error) {
	deployment, ok := g.config.Chat.Models[input.Model]
	if !ok || len(input.Messages) < 1 || len(input.Messages) > g.config.Chat.MaxMessages {
		return nil, errors.New("invalid model or messages")
	}
	var inputBytes int64
	for _, m := range input.Messages {
		if (m.Role != "system" && m.Role != "user" && m.Role != "assistant") || !utf8.ValidString(m.Content) || strings.TrimSpace(m.Content) == "" {
			return nil, errors.New("invalid message")
		}
		inputBytes += int64(len(m.Content) + len(m.Role))
	}
	if inputBytes > g.config.Chat.MaxInputBytes {
		return nil, errors.New("input limit exceeded")
	}
	if input.MaxTokens != nil && input.MaxCompletionTokens != nil {
		return nil, errors.New("conflicting token caps")
	}
	limit := g.config.Chat.MaxOutputTokens
	for _, proposed := range []*int64{input.MaxTokens, input.MaxCompletionTokens} {
		if proposed != nil {
			if *proposed < 1 || *proposed > limit {
				return nil, errors.New("invalid token cap")
			}
			limit = *proposed
		}
	}
	body := map[string]any{"model": deployment, "messages": input.Messages, "stream": input.Stream, g.config.Chat.OutputTokenField: limit, "thinking": ThinkingOptions{Type: "disabled"}}
	if input.Stream {
		body["stream_options"] = StreamOptions{IncludeUsage: true}
	}
	if input.Thinking != nil {
		if input.Thinking.Type != "disabled" {
			return nil, errors.New("invalid thinking mode")
		}
		body["thinking"] = input.Thinking
	}
	return json.Marshal(body)
}

// writeBodyError preserves payload-too-large semantics without echoing parser input.
func writeBodyError(w http.ResponseWriter, err error) {
	var large *http.MaxBytesError
	if errors.As(err, &large) {
		writeAPIError(w, 413, "request_too_large")
		return
	}
	writeAPIError(w, 400, "invalid_json")
}

// streamChat forwards normalized bounded SSE and never invents a successful terminal event.
func (g *Gateway) streamChat(w http.ResponseWriter, resp *http.Response) {
	media, _, err := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	if err != nil || media != "text/event-stream" {
		writeAPIError(w, 502, "invalid_upstream_response")
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("X-Accel-Buffering", "no")
	w.WriteHeader(200)
	reader := &io.LimitedReader{R: resp.Body, N: g.config.MaxResponseBytes + 1}
	scanner := bufio.NewScanner(reader)
	scanner.Buffer(make([]byte, min(4096, g.config.MaxSSELineBytes)), g.config.MaxSSELineBytes)
	textSeen, finishSeen := false, false
	for scanner.Scan() {
		if reader.N <= 0 {
			streamError(w, "upstream_response_too_large")
			return
		}
		line := scanner.Text()
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		payload := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if payload == "[DONE]" {
			if !textSeen || !finishSeen {
				streamError(w, "upstream_incomplete")
				return
			}
			_, _ = io.WriteString(w, "data: [DONE]\n\n")
			_ = http.NewResponseController(w).Flush()
			return
		}
		var chunk StreamChunk
		if err := json.Unmarshal([]byte(payload), &chunk); err != nil || (len(chunk.Error) > 0 && string(chunk.Error) != "null") || len(chunk.Choices) > 1 {
			streamError(w, "invalid_upstream_event")
			return
		}
		if chunk.Choices == nil {
			streamError(w, "invalid_upstream_event")
			return
		}
		for _, choice := range chunk.Choices {
			if choice.Index != 0 || (len(choice.Delta.ToolCalls) > 0 && string(choice.Delta.ToolCalls) != "null" && string(choice.Delta.ToolCalls) != "[]") {
				streamError(w, "unsupported_upstream_event")
				return
			}
			if choice.FinishReason != nil {
				if *choice.FinishReason != "stop" {
					streamError(w, "upstream_incomplete")
					return
				}
				finishSeen = true
			}
			if choice.Delta.Content != "" {
				textSeen = true
			}
		}
		if !validUsage(chunk.Usage) {
			streamError(w, "invalid_upstream_usage")
			return
		}
		chunk.Error = nil
		data, err := json.Marshal(chunk)
		if err != nil {
			streamError(w, "invalid_upstream_event")
			return
		}
		if _, err = w.Write(append(append([]byte("data: "), data...), '\n', '\n')); err != nil {
			return
		}
		if err = http.NewResponseController(w).Flush(); err != nil {
			return
		}
	}
	streamError(w, "upstream_incomplete")
}

// streamError deliberately omits [DONE], which makes the existing client reject partial output.
func streamError(w http.ResponseWriter, code string) {
	b, _ := json.Marshal(map[string]any{"error": map[string]string{"code": code, "message": code}})
	_, _ = w.Write(append(append([]byte("data: "), b...), '\n', '\n'))
	_ = http.NewResponseController(w).Flush()
}

// validUsage rejects negative counters but never uses provider counters to refund reservations.
func validUsage(usage *ChatUsage) bool {
	return usage == nil || (usage.PromptTokens >= 0 && usage.CompletionTokens >= 0 && usage.TotalTokens >= 0)
}

// jsonChat returns only a complete plain-text choice from a bounded upstream JSON response.
func (g *Gateway) jsonChat(w http.ResponseWriter, resp *http.Response) {
	media, _, err := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	if err != nil || media != "application/json" {
		writeAPIError(w, 502, "invalid_upstream_response")
		return
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, g.config.MaxResponseBytes+1))
	if err != nil || int64(len(b)) > g.config.MaxResponseBytes {
		writeAPIError(w, 502, "invalid_upstream_response")
		return
	}
	var result struct {
		Choices []struct {
			Index   int `json:"index"`
			Message struct {
				Role      string          `json:"role"`
				Content   string          `json:"content"`
				ToolCalls json.RawMessage `json:"tool_calls"`
			} `json:"message"`
			FinishReason string `json:"finish_reason"`
		} `json:"choices"`
		Usage *ChatUsage      `json:"usage"`
		Error json.RawMessage `json:"error"`
	}
	if json.Unmarshal(b, &result) != nil || len(result.Choices) != 1 || (len(result.Error) > 0 && string(result.Error) != "null") || result.Choices[0].Index != 0 || result.Choices[0].FinishReason != "stop" || result.Choices[0].Message.Content == "" || !validUsage(result.Usage) {
		writeAPIError(w, 502, "invalid_upstream_response")
		return
	}
	choice := result.Choices[0]
	if len(choice.Message.ToolCalls) > 0 && string(choice.Message.ToolCalls) != "null" && string(choice.Message.ToolCalls) != "[]" {
		writeAPIError(w, 502, "unsupported_upstream_event")
		return
	}
	writeJSON(w, 200, map[string]any{"object": "chat.completion", "choices": []any{map[string]any{"index": 0, "message": map[string]string{"role": "assistant", "content": choice.Message.Content}, "finish_reason": "stop"}}, "usage": result.Usage})
}
