package main

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"sync"
	"time"
)

type TokenRecord struct {
	Hash             string           `json:"sha256"`
	CreatedAt        time.Time        `json:"created_at"`
	ExpiresAt        time.Time        `json:"expires_at"`
	Revoked          bool             `json:"revoked"`
	DailyRequests    map[string]int64 `json:"daily_requests"`
	TotalRequests    int64            `json:"total_requests"`
	ReservedMicroUSD int64            `json:"reserved_microusd"`
}

type State struct {
	Version          int                     `json:"version"`
	Tokens           map[string]*TokenRecord `json:"tokens"`
	ReservedMicroUSD int64                   `json:"reserved_microusd"`
}

type Store struct {
	mu          sync.Mutex
	path        string
	lockFile    *os.File
	state       State
	config      Config
	active      int
	activeUsers map[string]int
}

type APIError struct {
	Status int
	Code   string
}

// Error returns a stable public code without including request or upstream content.
func (e *APIError) Error() string { return e.Code }

var tokenID = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$`)
var dateKey = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}$`)

// openStore opens private durable quota state under an exclusive process lock.
func openStore(c Config) (*Store, error) {
	dir := filepath.Dir(c.StateFile)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() || info.Mode().Perm()&0077 != 0 {
		return nil, errors.New("state directory must be private (0700)")
	}
	lock, err := acquireFileLock(c.StateFile + ".lock")
	if err != nil {
		return nil, err
	}
	s := &Store{path: c.StateFile, lockFile: lock, config: c, activeUsers: make(map[string]int),
		state: State{Version: 1, Tokens: make(map[string]*TokenRecord)}}
	info, err = os.Lstat(c.StateFile)
	if errors.Is(err, os.ErrNotExist) {
		if err = s.persist(s.state); err != nil {
			s.Close()
			return nil, err
		}
		return s, nil
	}
	if err != nil || !info.Mode().IsRegular() || info.Mode().Perm() != 0600 || info.Size() > 16<<20 {
		s.Close()
		return nil, errors.New("state must be a bounded regular 0600 file")
	}
	f, err := openPrivateFile(c.StateFile)
	if err != nil {
		s.Close()
		return nil, err
	}
	defer f.Close()
	d := json.NewDecoder(io.LimitReader(f, 16<<20))
	d.DisallowUnknownFields()
	if err = d.Decode(&s.state); err != nil {
		s.Close()
		return nil, errors.New("cannot decode quota state; refusing to reset it")
	}
	if err = requireJSONEnd(d); err != nil {
		s.Close()
		return nil, err
	}
	if err = s.validateState(); err != nil {
		s.Close()
		return nil, err
	}
	return s, nil
}

// Close releases the exclusive process lock without deleting the lock inode.
func (s *Store) Close() error {
	if s.lockFile == nil {
		return nil
	}
	err := s.lockFile.Close()
	s.lockFile = nil
	return err
}

// validateState rejects corrupt accounting instead of silently restoring unused quota.
func (s *Store) validateState() error {
	if s.state.Version != 1 || s.state.Tokens == nil || s.state.ReservedMicroUSD < 0 || len(s.state.Tokens) > s.config.MaxTokensCount {
		return errors.New("invalid quota state")
	}
	var total int64
	seen := make(map[string]bool)
	for id, t := range s.state.Tokens {
		if !tokenID.MatchString(id) || t == nil || len(t.Hash) != 64 || seen[t.Hash] || t.ExpiresAt.IsZero() || t.CreatedAt.IsZero() || t.DailyRequests == nil || t.TotalRequests < 0 || t.ReservedMicroUSD < 0 || total > math.MaxInt64-t.ReservedMicroUSD {
			return errors.New("invalid token quota state")
		}
		if _, err := hex.DecodeString(t.Hash); err != nil {
			return errors.New("invalid token digest")
		}
		seen[t.Hash] = true
		var requests int64
		for day, count := range t.DailyRequests {
			if !dateKey.MatchString(day) || count < 0 || requests > math.MaxInt64-count {
				return errors.New("invalid daily quota state")
			}
			requests += count
		}
		if requests != t.TotalRequests {
			return errors.New("inconsistent daily request accounting")
		}
		total += t.ReservedMicroUSD
	}
	if total != s.state.ReservedMicroUSD {
		return errors.New("inconsistent lifetime budget accounting")
	}
	return nil
}

// persist atomically replaces state and fsyncs both its data and containing directory.
func (s *Store) persist(state State) error {
	b, err := json.Marshal(state)
	if err != nil {
		return err
	}
	dir := filepath.Dir(s.path)
	f, err := os.CreateTemp(dir, ".quota-*")
	if err != nil {
		return err
	}
	name := f.Name()
	defer os.Remove(name)
	if _, err = f.Write(b); err != nil {
		f.Close()
		return err
	}
	if err = f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err = f.Close(); err != nil {
		return err
	}
	if err = os.Rename(name, s.path); err != nil {
		return err
	}
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}

// cloneState isolates proposed reservations until their durable commit succeeds.
func cloneState(old State) State {
	next := State{Version: old.Version, ReservedMicroUSD: old.ReservedMicroUSD, Tokens: make(map[string]*TokenRecord, len(old.Tokens))}
	for id, t := range old.Tokens {
		copy := *t
		copy.DailyRequests = make(map[string]int64, len(t.DailyRequests))
		for day, n := range t.DailyRequests {
			copy.DailyRequests[day] = n
		}
		next.Tokens[id] = &copy
	}
	return next
}

// digestToken derives the only token representation persisted by the server.
func digestToken(raw string) string {
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:])
}

// findToken compares digests in constant time and returns the matching opaque identity.
func (s *Store) findToken(hash string, now time.Time) (string, *TokenRecord, error) {
	for id, t := range s.state.Tokens {
		if subtle.ConstantTimeCompare([]byte(t.Hash), []byte(hash)) == 1 {
			if t.Revoked || !now.Before(t.ExpiresAt) {
				return "", nil, &APIError{401, "invalid_token"}
			}
			return id, t, nil
		}
	}
	return "", nil, &APIError{401, "invalid_token"}
}

// Authenticate checks a token without consuming quota or contacting an upstream.
func (s *Store) Authenticate(hash string, now time.Time) (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	id, _, err := s.findToken(hash, now)
	return id, err
}

// Begin bounds concurrent work before accepting request bodies into memory.
func (s *Store) Begin(hash string, now time.Time) (func(), error) {
	s.mu.Lock()
	id, t, err := s.findToken(hash, now)
	if err != nil {
		s.mu.Unlock()
		return nil, err
	}
	if t.DailyRequests[now.UTC().Format("2006-01-02")] >= s.config.PerUserDailyRequests {
		s.mu.Unlock()
		return nil, &APIError{429, "daily_request_limit"}
	}
	if s.active >= s.config.GlobalConcurrency || s.activeUsers[id] >= s.config.PerUserConcurrency {
		s.mu.Unlock()
		return nil, &APIError{429, "concurrency_limit"}
	}
	s.active++
	s.activeUsers[id]++
	s.mu.Unlock()
	var once sync.Once
	return func() { once.Do(func() { s.mu.Lock(); s.active--; s.activeUsers[id]--; s.mu.Unlock() }) }, nil
}

// Reserve permanently deducts a conservative request allowance before any upstream call.
func (s *Store) Reserve(hash string, charge int64, now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	id, t, err := s.findToken(hash, now)
	if err != nil {
		return err
	}
	day := now.UTC().Format("2006-01-02")
	if t.DailyRequests[day] >= s.config.PerUserDailyRequests {
		return &APIError{429, "daily_request_limit"}
	}
	if charge < 1 || s.state.ReservedMicroUSD > s.config.BudgetMicroUSD || charge > s.config.BudgetMicroUSD-s.state.ReservedMicroUSD {
		return &APIError{429, "budget_exhausted"}
	}
	if t.TotalRequests == math.MaxInt64 || t.ReservedMicroUSD > math.MaxInt64-charge {
		return &APIError{503, "accounting_unavailable"}
	}
	next := cloneState(s.state)
	next.ReservedMicroUSD += charge
	next.Tokens[id].ReservedMicroUSD += charge
	next.Tokens[id].DailyRequests[day]++
	next.Tokens[id].TotalRequests++
	if err = s.persist(next); err != nil {
		return &APIError{503, "accounting_unavailable"}
	}
	s.state = next
	return nil
}

// Usage returns counts for this identity and conservative remaining monetary allowance.
func (s *Store) Usage(hash string, now time.Time) (map[string]any, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, t, err := s.findToken(hash, now)
	if err != nil {
		return nil, err
	}
	remaining := s.config.BudgetMicroUSD - s.state.ReservedMicroUSD
	if remaining < 0 {
		remaining = 0
	}
	return map[string]any{
		"total_requests":            t.TotalRequests,
		"daily_requests":            t.DailyRequests[now.UTC().Format("2006-01-02")],
		"daily_request_limit":       s.config.PerUserDailyRequests,
		"reserved_microusd":         t.ReservedMicroUSD,
		"budget_remaining_microusd": remaining,
		"expires_at":                t.ExpiresAt.UTC().Format(time.RFC3339),
		"accounting":                "conservative_reservations_not_provider_billing",
	}, nil
}

// AddToken persists a new digest while preventing identity reuse or unexpected token growth.
func (s *Store) AddToken(id, hash string, expires, now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	limit, _ := time.Parse(time.RFC3339, s.config.ExpireAt)
	if !tokenID.MatchString(id) || len(hash) != 64 || !expires.After(now) || expires.After(limit) {
		return errors.New("invalid token identity, digest, or expiry")
	}
	if _, err := hex.DecodeString(hash); err != nil {
		return errors.New("invalid token digest")
	}
	if _, exists := s.state.Tokens[id]; exists {
		return errors.New("token identity already exists; use a new identity")
	}
	if len(s.state.Tokens) >= s.config.MaxTokensCount {
		return errors.New("token count limit reached")
	}
	for _, t := range s.state.Tokens {
		if t.Hash == hash {
			return errors.New("token digest already exists")
		}
	}
	next := cloneState(s.state)
	next.Tokens[id] = &TokenRecord{Hash: hash, CreatedAt: now.UTC(), ExpiresAt: expires.UTC(), DailyRequests: make(map[string]int64)}
	if err := s.persist(next); err != nil {
		return err
	}
	s.state = next
	return nil
}

// RevokeToken retains its accounting history while permanently disabling authentication.
func (s *Store) RevokeToken(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, exists := s.state.Tokens[id]; !exists {
		return fmt.Errorf("unknown token identity")
	}
	next := cloneState(s.state)
	next.Tokens[id].Revoked = true
	if err := s.persist(next); err != nil {
		return err
	}
	s.state = next
	return nil
}
