# Desktop conversation index

The MyType helper uses the same AgentsView source revision as the previous
desktop component. A small patch wires in a local policy. Build from a local
AgentsView checkout containing commit
`2e0de4ada44f0742c7fd7efc04104396423e558c` and its generated LiteLLM pricing
snapshot. The archive export ignores working tree edits. The script checks
the snapshot digest, compiles the isolated SQLite probe and builds an arm64
helper with FTS5 and disabled telemetry. It does not touch a running application.

```sh
bash scripts/agent-index/build.sh "$AGENTSVIEW_SOURCE" "$PWD/.build/desktop-index"
export AGENTSVIEW_BINARY="$PWD/.build/desktop-index/agentsview"
export AGENTSVIEW_LICENSE="$PWD/.build/desktop-index/AGENTSVIEW_LICENSE"
```

Pass these variables to the normal packaging workflow. Reuse a verified
installed compact helper for later builds. The helper remains MIT licensed
under the upstream license included in the app.

## Search and updating

The managed profile sets `vector.embed.compact_dialogue`. The dialogue archive
and its FTS index retain their existing scope. Enabled semantic indexing keeps
top-level user turns of 8–512 Unicode code points and the latest contiguous
assistant reply of 100–1,024 code points per session. A conversation containing
only very short requests or long pasted texts may have no semantic entry. Its
text remains searchable. New input can take 5 minutes of quiet or up to 15
minutes of continuous sync before an embedding job starts. The first compact
pass is scheduled within 30 seconds. An hourly backstop reconciles expiry.

Existing model fingerprints, chunk sizes, content hashes and original message
offsets stay intact. The first pass retires excluded vectors, preserving matching
eligible vectors. During a refresh, up to 16 MiB of matching vectors can survive
changes of ordinal keys in memory. Deleting the last owner still clears the
persistent cache. A model change or explicit full rebuild bypasses old results.

The first desktop search page supplements hybrid or FTS retrieval with local
Han bigrams, Latin words and limited spelling tolerance. It scores terms across
sessions with BM25 length normalization, extra weight for user turns, co-occurrence
and recency. The optional pass respects source, message time and session scope.
It falls back to the normal result on timeout or if the scan exceeds 100,000
rows or 48 MiB. No additional model or service is required.

For hybrid searches without message time bounds, preserve the main search's
unit ranks. Count at most two further hits per session at reduced weight and
limit the influence of partial matches. Apply a capped length correction for
conversations with more than 16 user turns. The existing session metadata
join supplies the count without fetching additional messages.
