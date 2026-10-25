package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

const maximumExpiry = "2027-10-22T00:00:00Z"

// Covers ten minutes of recording plus bounded connection and finalization time.
const maximumAudioSessionSeconds int64 = 630

// Bounds cumulative wire traffic for repeated full-text snapshots without buffering the session.
const maximumAudioSessionResponseBytes int64 = 512 << 20

type Config struct {
	ListenAddr               string      `json:"listen_addr"`
	StateFile                string      `json:"state_file"`
	EnableInference          bool        `json:"enable_inference"`
	ProviderBillingVerified  bool        `json:"provider_billing_verified"`
	AllowedUpstreamHosts     []string    `json:"allowed_upstream_hosts"`
	ExpireAt                 string      `json:"expire_at"`
	BudgetMicroUSD           int64       `json:"budget_microusd"`
	GlobalConcurrency        int         `json:"global_concurrency"`
	PerUserConcurrency       int         `json:"per_user_concurrency"`
	PerUserDailyRequests     int64       `json:"per_user_daily_requests"`
	MaxTokensCount           int         `json:"max_tokens_count"`
	TokenValidDays           int         `json:"token_valid_days"`
	MaxJSONBodyBytes         int64       `json:"max_json_body_bytes"`
	MaxAudioBodyBytes        int64       `json:"max_audio_body_bytes"`
	MaxResponseBytes         int64       `json:"max_response_bytes"`
	MaxSSELineBytes          int         `json:"max_sse_line_bytes"`
	UpstreamTimeoutSeconds   int         `json:"upstream_timeout_seconds"`
	ReadHeaderTimeoutSeconds int         `json:"read_header_timeout_seconds"`
	ReadTimeoutSeconds       int         `json:"read_timeout_seconds"`
	WriteTimeoutSeconds      int         `json:"write_timeout_seconds"`
	IdleTimeoutSeconds       int         `json:"idle_timeout_seconds"`
	Chat                     ChatConfig  `json:"chat"`
	Audio                    AudioConfig `json:"audio"`
}

type ChatConfig struct {
	Enabled                             bool              `json:"enabled"`
	ProviderVerified                    bool              `json:"provider_verified"`
	Endpoint                            string            `json:"endpoint"`
	APIKeyFile                          string            `json:"api_key_file"`
	Models                              map[string]string `json:"models"`
	MaxMessages                         int               `json:"max_messages"`
	MaxInputBytes                       int64             `json:"max_input_bytes"`
	MaxOutputTokens                     int64             `json:"max_output_tokens"`
	OutputTokenField                    string            `json:"output_token_field"`
	BaseInputTokenOverhead              int64             `json:"base_input_token_overhead"`
	PerMessageTokenOverhead             int64             `json:"per_message_token_overhead"`
	InputPricePerMillionTokensMicroUSD  int64             `json:"input_price_per_million_tokens_microusd"`
	OutputPricePerMillionTokensMicroUSD int64             `json:"output_price_per_million_tokens_microusd"`
	RequestChargeMicroUSD               int64             `json:"request_charge_microusd"`
}

type AudioConfig struct {
	Enabled                 bool   `json:"enabled"`
	ProviderVerified        bool   `json:"provider_verified"`
	Endpoint                string `json:"endpoint"`
	SecretsFile             string `json:"secrets_file"`
	ResourceID              string `json:"resource_id"`
	MaxSessionSeconds       int64  `json:"max_session_seconds"`
	InitialTimeoutSeconds   int    `json:"initial_timeout_seconds"`
	MaxInitialFrameBytes    int64  `json:"max_initial_frame_bytes"`
	MaxFrameBytes           int64  `json:"max_frame_bytes"`
	MaxSessionResponseBytes int64  `json:"max_session_response_bytes"`
	PricePerHourMicroUSD    int64  `json:"price_per_hour_microusd"`
	SessionChargeMicroUSD   int64  `json:"session_charge_microusd"`
}

// defaultConfig returns conservative limits with every upstream disabled.
func defaultConfig() Config {
	return Config{
		ListenAddr: "127.0.0.1:8080", StateFile: ".state/state.json", ExpireAt: maximumExpiry,
		AllowedUpstreamHosts: []string{"api.deepseek.com", "openspeech.bytedance.com"},
		GlobalConcurrency:    2, PerUserConcurrency: 1, PerUserDailyRequests: 100,
		MaxTokensCount: 128, TokenValidDays: 30, MaxJSONBodyBytes: 65536,
		MaxAudioBodyBytes: 2100000, MaxResponseBytes: 262144, MaxSSELineBytes: 65536,
		UpstreamTimeoutSeconds: 30, ReadHeaderTimeoutSeconds: 5, ReadTimeoutSeconds: 30,
		WriteTimeoutSeconds: 45, IdleTimeoutSeconds: 60,
		Chat: ChatConfig{MaxMessages: 8, MaxInputBytes: 16384, MaxOutputTokens: 1024,
			OutputTokenField: "max_tokens", BaseInputTokenOverhead: 128, PerMessageTokenOverhead: 64},
		Audio: AudioConfig{Endpoint: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async", ResourceID: "volc.seedasr.sauc.duration", MaxSessionSeconds: 120, InitialTimeoutSeconds: 5, MaxInitialFrameBytes: 16384, MaxFrameBytes: 65536, MaxSessionResponseBytes: 1048576},
	}
}

// loadConfig reads a strict JSON configuration and resolves paths relative to it.
func loadConfig(path string) (Config, error) {
	c := defaultConfig()
	f, err := os.Open(path)
	if err != nil {
		return c, err
	}
	defer f.Close()
	d := json.NewDecoder(io.LimitReader(f, 1<<20))
	d.DisallowUnknownFields()
	if err = d.Decode(&c); err != nil {
		return c, fmt.Errorf("invalid configuration: %w", err)
	}
	if err = requireJSONEnd(d); err != nil {
		return c, err
	}
	base, err := filepath.Abs(filepath.Dir(path))
	if err != nil {
		return c, err
	}
	for _, p := range []*string{&c.StateFile, &c.Chat.APIKeyFile, &c.Audio.SecretsFile} {
		if *p != "" && !filepath.IsAbs(*p) {
			*p = filepath.Join(base, *p)
		}
	}
	return c, c.validate()
}

// requireJSONEnd rejects trailing JSON values rather than silently ignoring them.
func requireJSONEnd(d *json.Decoder) error {
	var extra any
	if err := d.Decode(&extra); err != io.EOF {
		return errors.New("unexpected trailing JSON")
	}
	return nil
}

// validate fails closed on unsafe endpoints, unbounded limits, and unpriced inference.
func (c Config) validate() error {
	host, port, err := net.SplitHostPort(c.ListenAddr)
	if err != nil || port == "" || net.ParseIP(host) == nil || !net.ParseIP(host).IsLoopback() {
		return errors.New("listen_addr must use a loopback IP and port; terminate TLS in a local reverse proxy")
	}
	expiry, err := time.Parse(time.RFC3339, c.ExpireAt)
	limit, _ := time.Parse(time.RFC3339, maximumExpiry)
	if err != nil || expiry.After(limit) || expiry.IsZero() {
		return errors.New("expire_at exceeds the credit safety deadline")
	}
	if c.StateFile == "" || c.BudgetMicroUSD < 0 {
		return errors.New("state_file and nonnegative budget are required")
	}
	if c.GlobalConcurrency < 1 || c.GlobalConcurrency > 32 || c.PerUserConcurrency < 1 || c.PerUserConcurrency > c.GlobalConcurrency || c.PerUserDailyRequests < 1 || c.PerUserDailyRequests > 100000 || c.MaxTokensCount < 1 || c.MaxTokensCount > 10000 || c.TokenValidDays < 1 || c.TokenValidDays > 365 {
		return errors.New("invalid concurrency or token limits")
	}
	if c.MaxJSONBodyBytes < 1024 || c.MaxJSONBodyBytes > 1<<20 || c.MaxAudioBodyBytes < 1024 || c.MaxAudioBodyBytes > 4<<20 || c.MaxResponseBytes < 1024 || c.MaxResponseBytes > 4<<20 || c.MaxSSELineBytes < 256 || int64(c.MaxSSELineBytes) > c.MaxResponseBytes {
		return errors.New("invalid request or response size limits")
	}
	if c.UpstreamTimeoutSeconds < 1 || c.UpstreamTimeoutSeconds > 30 || c.ReadHeaderTimeoutSeconds < 1 || c.ReadHeaderTimeoutSeconds > 10 || c.ReadTimeoutSeconds < 1 || c.ReadTimeoutSeconds > 60 || c.WriteTimeoutSeconds < c.UpstreamTimeoutSeconds || c.WriteTimeoutSeconds > 120 || c.IdleTimeoutSeconds < 1 || c.IdleTimeoutSeconds > 120 {
		return errors.New("invalid HTTP timeouts")
	}
	if c.Chat.MaxMessages < 1 || c.Chat.MaxMessages > 64 || c.Chat.MaxInputBytes < 1 || c.Chat.MaxInputBytes > c.MaxJSONBodyBytes || c.Chat.MaxOutputTokens < 1 || c.Chat.MaxOutputTokens > 8192 || c.Chat.BaseInputTokenOverhead < 128 || c.Chat.BaseInputTokenOverhead > 65536 || c.Chat.PerMessageTokenOverhead < 64 || c.Chat.PerMessageTokenOverhead > 65536 {
		return errors.New("invalid chat token or message limits")
	}
	if c.Chat.OutputTokenField != "max_tokens" && c.Chat.OutputTokenField != "max_completion_tokens" {
		return errors.New("invalid output_token_field")
	}
	if c.Audio.Endpoint != "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async" || c.Audio.ResourceID != "volc.seedasr.sauc.duration" {
		return errors.New("audio requires the existing fixed Volcano Seed ASR endpoint and duration resource")
	}
	if c.Audio.MaxSessionSeconds < 1 || c.Audio.MaxSessionSeconds > maximumAudioSessionSeconds || c.Audio.InitialTimeoutSeconds < 1 || c.Audio.InitialTimeoutSeconds > 10 || c.Audio.MaxInitialFrameBytes < 256 || c.Audio.MaxInitialFrameBytes > 65536 || c.Audio.MaxFrameBytes < c.Audio.MaxInitialFrameBytes || c.Audio.MaxFrameBytes > 262144 || c.Audio.MaxSessionResponseBytes < c.Audio.MaxFrameBytes || c.Audio.MaxSessionResponseBytes > maximumAudioSessionResponseBytes {
		return errors.New("invalid audio session limits")
	}
	if len(c.AllowedUpstreamHosts) != 2 || c.AllowedUpstreamHosts[0] != "api.deepseek.com" || c.AllowedUpstreamHosts[1] != "openspeech.bytedance.com" {
		return errors.New("this deployment permits only the existing DeepSeek and Volcano upstreams")
	}
	if c.Chat.Endpoint != "" {
		if err := validateEndpoint(c.Chat.Endpoint, c.AllowedUpstreamHosts); err != nil {
			return err
		}
	}
	if err := validateModels(c.Chat.Models); err != nil {
		return err
	}
	for _, deployment := range c.Chat.Models {
		if deployment != "deepseek-v4-flash" {
			return errors.New("this gateway keeps the existing deepseek-v4-flash model")
		}
	}
	if c.EnableInference {
		if !c.ProviderBillingVerified {
			return errors.New("provider_billing_verified must be true before inference is enabled; Azure credits do not cover upstream API usage")
		}
		if c.Chat.Enabled {
			if !c.Chat.ProviderVerified || c.Chat.Endpoint == "" || c.Chat.APIKeyFile == "" || len(c.Chat.Models) == 0 || c.BudgetMicroUSD <= 0 {
				return errors.New("chat requires a verified provider, key file, models, and positive budget")
			}
			minimum, err := c.minimumChatCharge()
			if err != nil || c.Chat.RequestChargeMicroUSD < minimum || c.Chat.RequestChargeMicroUSD <= 0 || c.Chat.RequestChargeMicroUSD > c.BudgetMicroUSD {
				return errors.New("chat reservation does not cover the configured worst-case token price")
			}
		}
		if c.Audio.Enabled {
			if !c.Audio.ProviderVerified || c.Audio.SecretsFile == "" || c.BudgetMicroUSD <= 0 || c.Audio.PricePerHourMicroUSD <= 0 || c.Audio.PricePerHourMicroUSD > (math.MaxInt64-3599)/c.Audio.MaxSessionSeconds {
				return errors.New("audio requires verified provider billing, private credentials, positive budget, and a conservative hourly price")
			}
			minimum := (c.Audio.PricePerHourMicroUSD*c.Audio.MaxSessionSeconds + 3599) / 3600
			if c.Audio.SessionChargeMicroUSD < minimum || c.Audio.SessionChargeMicroUSD > c.BudgetMicroUSD {
				return errors.New("audio reservation does not cover the maximum session duration")
			}
		}
	}
	return nil
}

var modelName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._:/-]{0,127}$`)

// validateModels permits explicit harmless aliases only, never URLs or empty deployments.
func validateModels(models map[string]string) error {
	if len(models) > 32 {
		return errors.New("too many model aliases")
	}
	for alias, deployment := range models {
		if !modelName.MatchString(alias) || !modelName.MatchString(deployment) || strings.Contains(alias, "://") || strings.Contains(deployment, "://") {
			return errors.New("invalid model alias or deployment")
		}
	}
	return nil
}

// validateEndpoint accepts only the administrator-pinned original provider endpoint.
func validateEndpoint(raw string, allowedHosts []string) error {
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.User != nil || u.Host == "" || u.Port() != "" || u.Fragment != "" || u.RawPath != "" || u.Host != strings.ToLower(u.Host) || u.RawQuery != "" {
		return errors.New("upstream must be a canonical HTTPS endpoint without credentials, query, or custom ports")
	}
	allowed := false
	for _, host := range allowedHosts {
		if u.Host == host {
			allowed = true
		}
	}
	if !allowed || u.Host != "api.deepseek.com" || u.Path != "/chat/completions" {
		return errors.New("upstream is outside the fixed DeepSeek endpoint allowlist")
	}
	return nil
}

// minimumChatCharge reserves a byte-based input upper bound and the full output cap.
func (c Config) minimumChatCharge() (int64, error) {
	if c.Chat.InputPricePerMillionTokensMicroUSD <= 0 || c.Chat.OutputPricePerMillionTokensMicroUSD <= 0 {
		return 0, errors.New("positive conservative input and output prices are required")
	}
	input := c.Chat.MaxInputBytes + c.Chat.BaseInputTokenOverhead + int64(c.Chat.MaxMessages)*c.Chat.PerMessageTokenOverhead
	a, err := pricedTokens(input, c.Chat.InputPricePerMillionTokensMicroUSD)
	if err != nil {
		return 0, err
	}
	b, err := pricedTokens(c.Chat.MaxOutputTokens, c.Chat.OutputPricePerMillionTokensMicroUSD)
	if err != nil || a > math.MaxInt64-b {
		return 0, errors.New("price overflow")
	}
	return a + b, nil
}

// pricedTokens rounds upward in microdollars without overflowing integer arithmetic.
func pricedTokens(tokens, price int64) (int64, error) {
	const denominator int64 = 1000000
	if tokens <= 0 || price <= 0 || price > (math.MaxInt64-denominator+1)/tokens {
		return 0, errors.New("invalid or overflowing price")
	}
	return (tokens*price + denominator - 1) / denominator, nil
}

// readSecret requires a small private regular file and never includes its content in errors.
func readSecret(path string) (string, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return "", errors.New("cannot inspect upstream key file")
	}
	if !info.Mode().IsRegular() || info.Mode().Perm() != 0600 || info.Size() < 1 || info.Size() > 4096 {
		return "", errors.New("upstream key must be a regular 0600 file of at most 4096 bytes")
	}
	f, err := openPrivateFile(path)
	if err != nil {
		return "", errors.New("cannot open upstream key file")
	}
	defer f.Close()
	current, err := f.Stat()
	if err != nil || !os.SameFile(info, current) {
		return "", errors.New("upstream key file changed while opening")
	}
	b, err := io.ReadAll(io.LimitReader(f, 4097))
	if err != nil || len(b) > 4096 {
		return "", errors.New("cannot read upstream key")
	}
	key := strings.TrimSpace(string(b))
	if key == "" || strings.IndexFunc(key, func(r rune) bool { return r < 33 || r > 126 }) >= 0 {
		return "", errors.New("invalid upstream key format")
	}
	return key, nil
}
