package db

import (
	"context"
	"math"
	"sort"
	"strings"
	"time"
	"unicode"
)

// SetDialogueSearch enables supplemental session ranking for the desktop
// helper. Standalone archives and other content-search callers stay unchanged.
func (db *DB) SetDialogueSearch(enabled bool) { db.dialogueSearch.Store(enabled) }

type dialogueSearchFunc func(context.Context, ContentSearchFilter) (ContentSearchPage, error)

// Run independent keyword recall alongside the normal FTS or hybrid search.
// The latter remains authoritative for validation, errors and vector fallback.
func (db *DB) withDialogueSearch(ctx context.Context, f ContentSearchFilter, primary dialogueSearchFunc) (ContentSearchPage, error) {
	if !db.dialogueSearch.Load() || !db.IndexScopeReconcile() || !f.ExcludeSystem ||
		!f.IncludeOneShot || f.Cursor != 0 || f.IncludeChildren || f.IncludeAutomated ||
		len(f.Sources) != 1 || f.Sources[0] != "messages" || strings.Contains(f.Pattern, "\"") ||
		(f.Mode == "hybrid" && f.Scope != "top") {
		return primary(ctx, f)
	}
	terms := dialogueTerms(f.Pattern)
	if len(terms) == 0 {
		return primary(ctx, f)
	}
	aux, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	extra := make(chan []ContentMatch, 1)
	go func() {
		matches := db.dialogueMatches(aux, f, terms)
		if aux.Err() != nil {
			matches = nil
		}
		extra <- matches
	}()
	page, err := primary(ctx, f)
	if err != nil {
		return page, err
	}
	var matches []ContentMatch
	select {
	case matches = <-extra:
	case <-aux.Done():
		// A slow model can finish after the auxiliary deadline. Prefer
		// results that were already buffered before that deadline.
		select {
		case matches = <-extra:
		default:
		}
	}
	if f.Mode == "hybrid" && f.MessageFrom == "" && f.MessageTo == "" {
		page.Matches = rankDialogueHybrid(page.Matches, matches, f.Limit)
	} else if len(matches) > 0 {
		page.Matches = fuseDialogue(page.Matches, matches, f.Limit)
	}
	return page, ctx.Err()
}

// Bound spoken-query work. Han bigrams match unsegmented text even without a
// CJK FTS extension. Keep product names intact and skip conversational fillers.
func dialogueTerms(pattern string) []string {
	var terms []string
	add := func(s string) {
		if len(terms) >= 16 || len(s) < 2 {
			return
		}
		for _, t := range terms {
			if s == t {
				return
			}
		}
		terms = append(terms, s)
	}
	var previous rune
	var latin strings.Builder
	for _, r := range strings.ToLower(pattern + " ") {
		if asciiWord(r) {
			latin.WriteRune(r)
			previous = 0
			continue
		}
		add(latin.String())
		latin.Reset()
		if !unicode.Is(unicode.Han, r) {
			previous = 0
			continue
		}
		if previous != 0 && previous != '的' && r != '的' {
			word := string([]rune{previous, r})
			switch word {
			case "那个", "这个", "就是", "这些", "那些", "一下", "东西", "给我", "帮我", "今天", "昨天", "看看", "之前", "刚才", "最新", "有个", "一个", "我要":
			default:
				add(word)
			}
		}
		previous = r
	}
	return terms
}

func asciiWord(r rune) bool { return r >= 'a' && r <= 'z' || r >= '0' && r <= '9' }

// Fold ASCII in place on a copy so byte offsets remain aligned to the original
// body when building a redacted snippet, including mixed Han and Latin text.
func foldDialogue(body string) string {
	for i := 0; i < len(body); i++ {
		if body[i] >= 'A' && body[i] <= 'Z' {
			b := []byte(body)
			for j := i; j < len(b); j++ {
				if b[j] >= 'A' && b[j] <= 'Z' {
					b[j] += 'a' - 'A'
				}
			}
			return string(b)
		}
	}
	return body
}

func oneEdit(a, b string) bool {
	if len(a) > len(b) {
		a, b = b, a
	}
	if len(b)-len(a) > 1 {
		return false
	}
	i := 0
	for i < len(a) && a[i] == b[i] {
		i++
	}
	if i == len(a) {
		return true
	}
	if len(a) != len(b) {
		return a[i:] == b[i+1:]
	}
	return a[i+1:] == b[i+1:] || (i+1 < len(a) && a[i] == b[i+1] && a[i+1] == b[i] && a[i+2:] == b[i+2:])
}

// Give an exact word precedence over a single edit. Avoid fuzzy matching
// short abbreviations, numbers, code fragments and Han byte sequences.
func dialogueSpan(body, term string) (int, int, float64) {
	if !asciiWord(rune(term[0])) {
		if i := strings.Index(body, term); i >= 0 {
			return i, i + len(term), 1
		}
		return 0, 0, 0
	}
	lo, hi := 0, 0
	for i := 0; i < len(body); {
		if !asciiWord(rune(body[i])) {
			i++
			continue
		}
		j := i + 1
		for j < len(body) && asciiWord(rune(body[j])) {
			j++
		}
		if body[i:j] == term {
			return i, j, 1
		}
		if hi == 0 && len(term) >= 5 && len(term) <= 24 && term[0] >= 'a' && body[i] == term[0] && oneEdit(body[i:j], term) {
			lo, hi = i, j
		}
		i = j
	}
	if hi > 0 {
		return lo, hi, .45
	}
	return 0, 0, 0
}

type dialogueRank struct {
	hit                 ContentMatch
	tf, quality         [16]float64
	length, best, score float64
	latest              time.Time
}

// Use the same session, date, system-message and source predicates as the
// main search. No second persistent archive. Stop entirely on an incomplete
// scan rather than rank a partial corpus.
func (db *DB) dialogueMatches(ctx context.Context, f ContentSearchFilter, terms []string) []ContentMatch {
	scope, args := sessionScopeSubquery(f)
	if f.Mode == "hybrid" {
		scope, args = semanticSessionScopeSubquery(f)
	}
	dates, dateArgs := messageTimePredicate(f, "m.timestamp")
	rows, err := db.getReader().QueryContext(ctx, `
        SELECT m.session_id,s.project,s.agent,COALESCE(s.transcript_revision,''),
            m.role,m.ordinal,COALESCE(m.timestamp,''),m.content
        FROM messages m JOIN sessions s ON s.id=m.session_id
        WHERE m.is_sidechain=0 AND m.is_system=0 AND m.role IN ('user','assistant')
            AND NOT `+SubordinateSessionSQL("s")+`
            AND m.content<>'' AND `+SystemPrefixSQL("m.content", "m.role")+`
            AND m.`+scope+` AND `+dates, append(args, dateArgs...)...)
	if err != nil {
		return nil
	}
	defer rows.Close()
	byID := make(map[string]*dialogueRank)
	var df [16]int
	total, size := 0, 0
	for rows.Next() {
		var hit ContentMatch
		var body string
		if err := rows.Scan(&hit.SessionID, &hit.Project, &hit.Agent, &hit.TranscriptRevision, &hit.Role, &hit.Ordinal, &hit.Timestamp, &body); err != nil {
			return nil
		}
		size += len(body)
		if size > 48<<20 || total >= 100000 || ctx.Err() != nil {
			return nil
		}
		total++
		r := byID[hit.SessionID]
		if r == nil {
			r = &dialogueRank{}
			byID[hit.SessionID] = r
		}
		r.length++
		if t, err := time.Parse(time.RFC3339Nano, hit.Timestamp); err == nil && t.After(r.latest) {
			r.latest = t
		}
		weight := 1.
		if hit.Role == "user" {
			weight = 2
		}
		folded := foldDialogue(body)
		together := 0.
		lo, hi := 0, 0
		for i, term := range terms {
			a, b, strength := dialogueSpan(folded, term)
			if strength == 0 {
				continue
			}
			if r.tf[i] == 0 {
				df[i]++
			}
			r.tf[i] += strength * weight
			r.quality[i] = max(r.quality[i], strength)
			together += strength
			if hi == 0 || b-a > hi-lo {
				lo, hi = a, b
			}
		}
		if weight > 1 {
			together *= 1.2
		}
		if together > r.best || (together > 0 && together == r.best && hit.Ordinal > r.hit.Ordinal) {
			hit.Location = "message"
			hit.Snippet = f.BuildSnippet(body, lo, hi)
			r.hit = hit
			r.best = together
		}
	}
	if rows.Err() != nil || rows.Close() != nil || total == 0 {
		return nil
	}
	now := time.Now()
	var ranked []*dialogueRank
	n := float64(len(byID))
	for _, r := range byID {
		if r.best == 0 {
			continue
		}
		for i := range terms {
			idf := math.Log1p((n - float64(df[i]) + .5) / (float64(df[i]) + .5))
			tf := r.tf[i]
			r.score += r.quality[i] * idf * tf * 2.3 / (tf + 1.3*(.7+.3*r.length*n/float64(total)))
		}
		r.score *= 1 + .35*r.best/float64(len(terms))
		r.score *= 1 + .45*math.Exp(-max(0, now.Sub(r.latest).Hours())/(24*7))
		ranked = append(ranked, r)
	}
	sort.Slice(ranked, func(i, j int) bool {
		if ranked[i].score != ranked[j].score {
			return ranked[i].score > ranked[j].score
		}
		return ranked[i].hit.SessionID < ranked[j].hit.SessionID
	})
	matches := make([]ContentMatch, 0, min(f.Limit, len(ranked)))
	for _, r := range ranked[:min(f.Limit, len(ranked))] {
		matches = append(matches, r.hit)
	}
	if err := db.deriveLexicalUnits(ctx, matches); err != nil {
		return nil
	}
	return matches
}

// Hybrid already includes exact text. Keep its unit ranks as the main signal,
// with two diminishing corroborating hits at most. Very long threads have more
// chances to match, so discount them by at most half. Never use whole-thread
// length for a search restricted to a particular message interval.
func rankDialogueHybrid(primary, extra []ContentMatch, limit int) []ContentMatch {
	const offset = 8
	scores := make(map[string]float64)
	seen := make(map[string]int)
	var out []ContentMatch
	for i, m := range primary {
		id := m.SessionID
		if m.Subordinate || seen[id] >= 3 {
			continue
		}
		weight := math.Max(.5, math.Sqrt(16/float64(max(16, m.sessionUserTurns))))
		if seen[id] == 0 {
			out = append(out, m)
		} else {
			weight /= 6
		}
		seen[id]++
		scores[id] += weight / float64(offset+i+1)
	}
	// The supplemental pass emits one lead per session. A partial match
	// alone should not crowd out a more relevant semantic result.
	for i, m := range extra {
		if m.Subordinate {
			continue
		}
		if scores[m.SessionID] == 0 {
			out = append(out, m)
		}
		scores[m.SessionID] += .2 / float64(offset+i+1)
	}
	sort.SliceStable(out, func(i, j int) bool { return scores[out[i].SessionID] > scores[out[j].SessionID] })
	out = out[:min(len(out), limit)]
	for i := range out {
		score := scores[out[i].SessionID]
		out[i].Score = &score
	}
	return out
}

// Reciprocal-rank fusion by session, with one vote per list. Keep the primary
// evidence when both lists agree. The result remains a picker suggestion.
func fuseDialogue(primary, extra []ContentMatch, limit int) []ContentMatch {
	scores := make(map[string]float64)
	var out []ContentMatch
	for source, list := range [][]ContentMatch{primary, extra} {
		seen := map[string]bool{}
		for _, m := range list {
			if m.Subordinate || seen[m.SessionID] {
				continue
			}
			seen[m.SessionID] = true
			if scores[m.SessionID] == 0 {
				out = append(out, m)
			}
			scores[m.SessionID] += []float64{1, .83}[source] / float64(8+len(seen))
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return scores[out[i].SessionID] > scores[out[j].SessionID] })
	return out[:min(len(out), limit)]
}
