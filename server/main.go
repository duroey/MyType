package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"
)

// main runs the server or offline token administrator without printing credentials.
func main() {
	if err := run(os.Args[1:], os.Stderr); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

// run dispatches commands with a shared explicit configuration file.
func run(args []string, diagnostics io.Writer) error {
	if len(args) == 0 {
		return errors.New("usage: mytype-gateway serve|init-token|revoke-token --config gateway.example.json")
	}
	command := args[0]
	if command != "serve" && command != "init-token" && command != "revoke-token" {
		return errors.New("unknown command")
	}
	flags := flag.NewFlagSet(command, flag.ContinueOnError)
	flags.SetOutput(diagnostics)
	configPath := flags.String("config", "gateway.example.json", "configuration file")
	var id, out, expiry *string
	if command != "serve" {
		id = flags.String("id", "", "unique opaque identity")
	}
	if command == "init-token" {
		out = flags.String("out", "", "new private file receiving the token")
		expiry = flags.String("expires-at", "", "optional RFC3339 expiry before the service deadline")
	}
	if err := flags.Parse(args[1:]); err != nil {
		return err
	}
	if flags.NArg() != 0 {
		return errors.New("unexpected positional arguments")
	}
	c, err := loadConfig(*configPath)
	if err != nil {
		return err
	}
	store, err := openStore(c)
	if err != nil {
		return err
	}
	defer store.Close()
	switch command {
	case "init-token":
		return issueToken(store, *id, *out, *expiry, time.Now())
	case "revoke-token":
		return store.RevokeToken(*id)
	default:
		gateway, err := newGateway(c, store, nil, diagnostics)
		if err != nil {
			return err
		}
		server := &http.Server{Addr: c.ListenAddr, Handler: gateway,
			ReadHeaderTimeout: time.Duration(c.ReadHeaderTimeoutSeconds) * time.Second,
			ReadTimeout:       time.Duration(c.ReadTimeoutSeconds) * time.Second,
			WriteTimeout:      time.Duration(c.WriteTimeoutSeconds) * time.Second,
			IdleTimeout:       time.Duration(c.IdleTimeoutSeconds) * time.Second,
			MaxHeaderBytes:    16 << 10}
		ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer cancel()
		serveError := make(chan error, 1)
		go func() { serveError <- server.ListenAndServe() }()
		select {
		case err = <-serveError:
			gateway.shutdown()
			if errors.Is(err, http.ErrServerClosed) {
				return nil
			}
			return err
		case <-ctx.Done():
			gateway.shutdown()
			shutdown, stop := context.WithTimeout(context.Background(), time.Duration(c.UpstreamTimeoutSeconds+1)*time.Second)
			defer stop()
			if err = server.Shutdown(shutdown); err != nil {
				_ = server.Close()
			}
			joined := make(chan struct{})
			go func() { gateway.requests.Wait(); close(joined) }()
			select {
			case <-joined:
			case <-shutdown.Done():
				return errors.New("gateway shutdown deadline exceeded")
			}
			return err
		}
	}
}

// issueToken writes 256 random bits once to a new 0600 file and stores only its digest.
func issueToken(store *Store, id, out, rawExpiry string, now time.Time) (err error) {
	if out == "" || !tokenID.MatchString(id) {
		return errors.New("init-token requires --id and --out")
	}
	limit, _ := time.Parse(time.RFC3339, store.config.ExpireAt)
	expires := now.AddDate(0, 0, store.config.TokenValidDays)
	if expires.After(limit) {
		expires = limit
	}
	if rawExpiry != "" {
		expires, err = time.Parse(time.RFC3339, rawExpiry)
		if err != nil {
			return errors.New("invalid token expiry")
		}
	}
	if !expires.After(now) || expires.After(limit) {
		return errors.New("token expiry must precede the service deadline")
	}
	parent, err := os.Stat(filepath.Dir(out))
	if err != nil || !parent.IsDir() || parent.Mode().Perm()&0077 != 0 {
		return errors.New("token output directory must already exist and be private (0700)")
	}
	f, err := os.OpenFile(out, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return errors.New("cannot create token output; existing files are never overwritten")
	}
	added := false
	defer func() {
		f.Close()
		if err != nil {
			_ = os.Remove(out)
			if added {
				_ = store.RevokeToken(id)
			}
		}
	}()
	random := make([]byte, 32)
	if _, err = rand.Read(random); err != nil {
		return errors.New("cannot generate token")
	}
	raw := hex.EncodeToString(random)
	if err = store.AddToken(id, digestToken(raw), expires, now); err != nil {
		return err
	}
	added = true
	if _, err = io.WriteString(f, raw+"\n"); err != nil {
		return errors.New("cannot save token")
	}
	if err = f.Sync(); err != nil {
		return errors.New("cannot sync token")
	}
	if err = f.Close(); err != nil {
		return errors.New("cannot close token file")
	}
	d, err := os.Open(filepath.Dir(out))
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}
