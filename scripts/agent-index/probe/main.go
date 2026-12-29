// Command probe verifies the packaged helper's policy using a private temporary
// SQLite archive and a deterministic local encoder. It never starts a server.
package main

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/spf13/pflag"
	"go.kenn.io/agentsview/internal/config"
	"go.kenn.io/agentsview/internal/db"
	"go.kenn.io/agentsview/internal/vector"
	kit "go.kenn.io/kit/vector"
)

func must(err error) {
	if err != nil {
		panic(err)
	}
}

func main() {
	ctx := context.Background()
	root, err := os.MkdirTemp("", "compact-dialogue-*")
	must(err)
	defer os.RemoveAll(root)
	// Exercise the daemon's actual TOML merge, including opt-in and opt-out.
	must(os.Setenv("AGENTSVIEW_DATA_DIR", root))
	load := func(option string, want bool) bool {
		data := "[vector.embed]\nmax_wait = \"15m\"\nbackstop_interval = \"1h\"\n" + option
		must(os.WriteFile(filepath.Join(root, "config.toml"), []byte(data), 0600))
		flags := pflag.NewFlagSet("serve", pflag.ContinueOnError)
		must(flags.Parse(nil))
		cfg, err := config.LoadPFlags(flags)
		must(err)
		policy := cfg.Vector.Embed
		if cfg.DataDir != root || policy.CompactDialogue != want || policy.MaxWait != "15m" || policy.BackstopInterval != "1h" {
			panic("daemon configuration did not load the requested dialogue policy")
		}
		return policy.CompactDialogue
	}
	load("", false)
	load("compact_dialogue = false\n", false)
	enabled := load("compact_dialogue = true\n", true)
	fmt.Println("daemon TOML defaults, opt-out and opt-in OK")
	d, err := db.Open(ctx, filepath.Join(root, "sessions.db"))
	must(err)
	defer d.Close()
	must(d.SetIndexScope(config.IndexScopeConfig{ActiveDays: 30}))
	d.SetDialogueSearch(enabled)
	ix, err := vector.Open(ctx, filepath.Join(root, "vectors.db"), false, 2048)
	must(err)
	defer ix.Close()
	const id = "codex:sample"
	now := time.Now().UTC()
	stamp := now.Format(time.RFC3339)
	must(d.UpsertSession(ctx, db.Session{ID: id, Project: "sample", Machine: "local", Agent: "codex", UserMessageCount: 4, MessageCount: 8, EndedAt: &stamp}))
	write := func(turns ...string) {
		var msgs []db.Message
		for i, text := range turns {
			role, content, _ := strings.Cut(text, ":")
			msgs = append(msgs, db.Message{SessionID: id, Ordinal: i, Role: role, Content: content, Timestamp: stamp})
		}
		must(d.ReplaceSessionMessages(ctx, id, msgs))
	}
	gen := kit.Generation{Model: "fixture", Dimensions: 3}
	var count int
	enc := func(ctx context.Context, texts []string) ([][]float32, error) {
		count += len(texts)
		out := make([][]float32, len(texts))
		for i := range texts {
			out[i] = []float32{1, 0, 0}
		}
		return out, nil
	}
	build := func(label string, want int) {
		count = 0
		result, err := ix.Build(ctx, d, enc, gen, vector.BuildOptions{BatchSize: 4, Concurrency: 1})
		must(err)
		fmt.Printf("%s: encoded=%d reused=%d removed=%d\n", label, count, result.Reuse.Reused, result.Refresh.Deleted)
		if count != want {
			panic(fmt.Sprintf("expected %d encodes", want))
		}
	}
	a, b := "user:请帮我准备下周的行程", "user:帮我安排一下酒店和机票"
	long := "assistant:独特短语 exampletool" + strings.Repeat("界", 1100)
	old, newer := "assistant:"+strings.Repeat("旧", 100), "assistant:"+strings.Repeat("新", 1024)
	write(a, old, b, long, "user:好的", newer)
	build("previous index", 6)
	ix.CompactDialogue = enabled
	if !ix.NeedsCompactPass(ctx) {
		panic("missing first compact pass")
	}
	build("switch without rebuilding", 0)
	if ix.NeedsCompactPass(ctx) {
		panic("first compact pass did not finish")
	}
	write("user:嗯", a, old, b, long, "user:好的", newer)
	build("positions changed", 0)
	write("user:嗯", b, old, a, long, "user:好的", newer)
	build("positions swapped", 0)
	write("user:嗯", b, old, a, long, "user:好的", newer, "user:还需要加一个备选的酒店", "assistant:"+strings.Repeat("另", 101))
	build("new request and answer", 2)
	build("unchanged", 0)
	// Two identical inputs in one batch have different owners.
	write("user:repeatable request", "user:repeatable request")
	build("same input twice", 1)
	gen.Model = "different-model"
	build("different embedding space", 1)
	write(a, old, b, long, "user:好的", newer)
	build("restore three eligible inputs", 3)
	f := db.ContentSearchFilter{Mode: "fts", Agent: "codex", Sources: []string{"messages"}, ExcludeSystem: true, IncludeOneShot: true, Limit: 10}
	search := func(pattern string, want int) {
		f.Pattern = pattern
		page, err := d.SearchContent(ctx, f)
		must(err)
		if len(page.Matches) != want || (want > 0 && (page.Matches[0].SessionID != id || page.Matches[0].Subordinate)) {
			panic(fmt.Sprintf("search got %d, want %d", len(page.Matches), want))
		}
	}
	search("那个独特短语的文档", 1)
	search("examplteool", 1)
	f.Agent = "claude"
	search("那个独特短语", 0)
	f.Agent = "codex"
	f.MessageFrom = now.Add(time.Hour).Format(time.RFC3339)
	search("那个独特短语", 0)
	f.MessageFrom = ""
	write("user:短句")
	build("only excluded turns", 0)
	hit, err := ix.Search(ctx, enc, "lookup", 20)
	must(err)
	if len(hit) != 0 {
		panic("stale hits after removal")
	}
	fmt.Println("archive search, date and agent filters, cleanup OK")
}
