package vector

import (
	"context"
	"strings"
	"unicode/utf8"

	"go.kenn.io/agentsview/internal/db"
)

// compactDialogue consumes a complete, session-ordered message scan. Filtering
// happens after assembly, so excluded turns remain boundaries between replies.
// Keep the original content, offsets and keys so the existing generation works.
type compactDialogue struct {
	emit  func(db.EmbeddableUnit) error
	reply db.EmbeddableUnit
}

func (c *compactDialogue) finish() error {
	if c.reply.Kind == "" {
		return nil
	}
	u := c.reply
	c.reply = db.EmbeddableUnit{}
	return c.emit(u)
}

func (c *compactDialogue) visit(u db.EmbeddableUnit) error {
	if c.reply.Kind != "" && c.reply.SessionID != u.SessionID {
		if err := c.finish(); err != nil {
			return err
		}
	}
	if u.Deleted {
		return c.emit(u)
	}
	if u.Subordinate {
		return nil
	}
	n := utf8.RuneCountInString(u.Content)
	switch u.Kind {
	case "user":
		if n >= 8 && n <= 512 && strings.TrimSpace(u.Content) != "" {
			return c.emit(u)
		}
	case "run":
		if n >= 100 && n <= 1024 && strings.TrimSpace(u.Content) != "" {
			c.reply = u
		}
	}
	return nil
}

// An ordinal-only identity can disappear before Fill sees its replacement.
// Take a bounded, per-pass copy of just the vectors requested by changed
// documents while the old rows still exist. Never retain deleted text or
// keep an orphan cache on disk. Checkpointing still uses the new owner.
func (c *chunkReuse) carryInput(ctx context.Context, hash string) error {
	if c.bypass || c.dimensions <= 0 || len(c.carried) >= (16<<20)/(4*c.dimensions) {
		return nil
	}
	if _, ok := c.carried[hash]; ok {
		return nil
	}
	v, hit, err := c.cachedVector(ctx, hash)
	if err != nil || !hit {
		return err
	}
	if c.carried == nil {
		c.carried = make(map[string][]float32)
		c.carriedSpace = c.fingerprint
	}
	c.carried[hash] = v
	return nil
}

// NeedsCompactPass allows the first installation to reuse a compatible index
// promptly. Later launches use the ordinary quiet period.
func (ix *Index) NeedsCompactPass(ctx context.Context) bool {
	if !ix.CompactDialogue {
		return false
	}
	_, present, err := ix.metaGet(ctx, compactPassKey)
	return err == nil && !present
}

const compactPassKey = "compact_dialogue_v1"
