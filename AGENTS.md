# mbaete

D port of the vendored Python coding agent (clone under `vendor/`, never named in
sources, docs or comments). Core-loop parity first: agent loop, provider client, tools, edit, session/context, config, REPL. Defer a2a/acp servers, audit, metaskills, sandbox runtimes, secret encryption.

## Reference (read-only)
- The reference implementation is a gitignored clone under `vendor/`: never edit it,
  never run its Makefile or pytest as project commands.
- Behavior is defined by the clone's `docs.md/` (29 files), its `ChangeLog.md`, and
  `agent.py` (15.7k LOC, the loop).
- Runtime state lives in `.mbaete/` (cache.db SQLite, HISTORY.md, continue.md): gitignored, not source.

## Toolchain
- LDC only here: `ldc2 1.43.0` (DMD frontend 2.113.0, LLVM 22.1.8) with `ldmd2`/`rdmd`, and `dub 1.42.0`, at `~/.dlang/ldc2-1.43.0/ldc2-1.43.0-linux-x86_64/bin`. dmd and gdc are not installed.
- `ldc2 -of=` does not expand `~`; it silently writes a literal path. Always pass absolute output paths.
- LDC 1.43 poisons uninitialized floating-point fields with NaN (`0x7ff8…`); every new float field needs an explicit `= 0`.
- dub.json already pins seven `--preview=` flags for ldc (`safer`, `dip1000`, `rvaluerefparam`, `in`, `fieldwise`, `systemVariables`, `fixImmutableConv`); build output lands in `build/mbaete`.

## Commands (verified on this machine)
- `dub build`, `dub build -b release-nobounds`
- `dub test`: no `-c unittest` (that configuration does not resolve here). dub excludes the main file `source/app.d` from the test build, so put unittest blocks in non-main modules and name them with `@("name")`.
- ASan: `DFLAGS="-g --fsanitize=address --link-defaultlib-shared" dub build --force`
- Fuzz: `ldc2 -O1 -g --fsanitize=fuzzer,address f.d`, entry point `extern(C) int LLVMFuzzerTestOneInput(const(ubyte*) data, size_t size)`.
- `release-betterc` only compiles code without std/GC; keep it for leaf modules (bindings, parsers).

## C bindings (ImportC, verified)
- ImportC reads C source files, not headers: write `source/c/<name>.c` containing `#include <name.h>`, then `import c.<name>;` in D. The `.di` interface is auto-generated.
- `-I` is for D files only; pass C include paths with `-P-I<path>` or `-Xcc=<flag>`. Link system libs with `-L-l<lib>`, e.g. `ldc2 -g -I=. use.d -L-lsqlite3`.
- Present with dev headers: sqlite3, openssl, curl, sodium. Pattern mirrors the author's bdwgc-d project (`source/c/gc.c`).

## Dependencies
Dub packages where available: `openai-d` (provider HTTP/streaming), `toml` (config), `mir-core` + `mir-ion` (declared because source imports `mir.algebraic` and `mir.ser.json` directly), SQLite via the ImportC pragma bridge `source/c/sqlite3.c` (d2sqlite3 evaluated and dropped: unused dep, no line reduction); libcurl via the ImportC bridge `source/c/curl.c` for the MCP HTTP transport (kept for direct transfer control; std.net.curl *can* surface response headers through `onReceiveHeader`, as `source/fetch.d` relies on). `sodium` waits for the secrets port. The registry has nothing for prompt-toolkit or BM25 ranking, so hand-roll those; MCP is hand-rolled in `source/mcp.d` (registry `mcp` and `mcp-d` evaluated and dropped). `vibe-d` only when/if the servers get ported. Query the registry with `https://code.dlang.org/api/packages/search?q=<term>`.
- openai-d caveat (verified): its response deserialization is strict (mir-ion requires `usage.prompt_tokens_details.audio_tokens`), so llama-swap replies fail `chatCompletion`. Keep its `ChatMessage`/`chatCompletionRequest` structs but POST directly with `std.net.curl` (`HTTP()`: a bare `HTTP http;` has a null handle; `post(url, body, http)`; `HTTP.Method.post` nested; `addRequestHeader`) and parse `choices[0].message.content` with `std.json`. Serialize requests with `mir.ser.json.serializeJson` (mir-core 1.7.4 has no `mir.json`). Default model `qwen3.6-35b-a3b` over `OPENAI_API_BASE=http://127.0.0.1:8080/v1`; llama-swap lists `bonsai-2-27b` first but its server fails to start.

## Port map
- `agent.py` loop -> `source/app.d` (`runTurns`: dispatch, tool messages, 200-turn cap; a line the prompt handles itself is dispatched at the prompt, never sent; system prompt in `source/session.d`, request fitting in `source/context.d`)
- `tool_call_repair.py` storm breaker -> `source/loopguard.d` (`LoopGuard`: window 6, third identical call suppressed, canonical args, mutating tools evict read-only entries; one guard per user request)
- assistant content sanitizer (`_sanitize_assistant_content` + leaked-head strips) -> `source/sanitize.d` (light head pass always on; full pass behind `--sanitize-thinking` / `sanitize_thinking`)
- litellm providers -> `source/provider.d`: std.net.curl POST + std.json, openai-d structs; `ChatReply`/`ToolCall` parse `tool_calls`, optional keys via pointer lookup (direct index throws); timeouts 10m idle / 30m total (Phobos default 2m idle trips a cold model load); a session `reasoning_effort` rides the request only when it names a real level (empty and `default` stay off the wire), and the model catalog comes from `GET {base}/models` behind a 300s fetch TTL -- the cache answers a read at any age, so Tab never goes to the network (`listModelIds`, `cachedModelIds`, `formatModelListing`); a non-2xx reply carries up to 2000 stripped body characters in the exception message, which is what the overflow classifier reads (`ensureSuccess`, `refusalBodyCap`)
- `tools.py` -> `source/tools.d` (phase 1 done: read/batch-read/write/edit/delete/list/grep + dispatch + schemas; replacement engine in `source/edit.d`; think, todo, outline, use_skill and fetch_url have their own lines); edit/patch semantics per docs.md
- `thinking.py` + `todo.py` -> `source/thinking.d` + `source/todo.d` (think scratchpad and todo checklist: per-session state on ToolContext, read-only for the loop guard)
- `outline.py` -> `source/outline.d` (declaration listing, directory survey, batch envelope; every file takes the heuristic pass, so the Python AST path is not ported; `symbol_spans` waits for audit.py)
- `fetch.py` -> `source/fetch.d` (fetch_url: arg validation in reference order, scheme/hostname/DNS/private-address check per redirect hop, manual redirect walk (max 10) so each hop is re-validated, 5MB body cap, binary/null sniff, charset->utf-8->latin-1 decode, hand-rolled HTML-to-text extractor with a bracketed note when markdown is asked for, spill past the output budget under the untrusted header; `checkUrlSafety` is exported so `skills_cli` reuses the same guard before it clones)
- CLI flags per the reference binary's `--help` (on PATH): `source/cli.d` (`std.getopt`, `CliError`) + `app.d`; tool caps live on `ToolContext` (`maxOutputBytes`/`maxReadLines`), not module constants; `--version` prints `productName versionString`, kept in step with dub.json at every release
- REPL interrupt (Ctrl-C/Esc) -> `app.d`: SIGINT handler sets a flag and calls `provider.abortInFlightRequest` (curl retries interrupted reads, so the request socket must be shut down); idle reads fail with EINTR and the line is abandoned
- `session.py` + SQLite cache -> `source/session.d` (HISTORY.md + continue.md resume + system-prompt assembly done: evidence line, instruction files, file-mode note, date, resume block last; instruction loading done per the reference module (discovery order, whole-file caps, wrappers, --no-instructions); /remember done: files a fact in the project AGENTS.md under ## Conventions, dedup normalizing case and spacing, the section created when absent, and `validateAgentsMd` checks the structure /init writes -- ## Workflow first, ## Conventions present) and `source/cache.d` (wired: consulted before each request, on by default,
  `--no-cache` bypasses)
- `memory.py` -> `source/memory.d` (auto-memory injection: `.mbaete/memory/MEMORY.md` parsed into heading-delimited entries (a heading starts one, unheaded top text is one of its own, the `<!-- bootstrap -->` line immediately before a heading marks it and is dropped from content, headings inside a fence do not count), bootstrap entries packed into 400 tokens first and 400 more given to the pack the task ranks, the pack taken by hand-rolled Okapi BM25 (k1 1.5, b 0.75, negative IDF floored to 0.25 of the corpus average, ASCII `[a-z0-9]+` tokens, top 5, file order breaking ties, an overflowing entry cut to what is left when that is over 20 tokens and dropped when it is not), `--memory-full`/`memory_full` injecting the whole file under a 200-line then 8000-character cap with the note where a cap bites, `--no-memory`/`no_memory` gating the lot including the guidance, the `<memory>` frame plus the standing `## Memory` note entering through `buildSystemPrompt`'s two trailing parameters (note after the evidence line, block after the instructions), `memoryRelPath` moved here from tools.d, and a file that will not read or parse counting as absent; a `/memory` command deferred)
- sprachspiel `context_overflow.rs` -> `source/context.d` (byte budget per
  request: `context_window` config x bytesPerToken, prune old tool results
  200->40 tokens, hold back middle turns oldest-first, non-destructive view;
  a 400/413/422 refusal retries once at a quarter budget; an overflow-shaped
  refusal condenses first instead -- `looksLikeContextOverflow` reads the
  strict-tier patterns off the body the provider now carries, and
  `dropMiddleTurns` groups messages into turns, scores the middle (errors
  +3, write/edit calls +5, think +2, snapshot recap +5), pins user turns
  except synthetic injections, drops the lowest-scoring half behind a model
  recap (the static compaction marker when the summary fails or is empty)
  and the caller retries the smaller view once at the full budget when it
  shrank, else falls through to the quarter-budget path; the overflow path
  is request-level only, history never rewritten (the reference mutates
  it), and an interrupted turn never re-sends; `/compact` is the command
  that rewrites it for real: `shrinkOldResults` cuts the tool results
  older turns left behind with the newest 2 turns kept whole, `--drop`
  lets the middle turns leave behind a recap written back into the
  session, and `invalidateIndexCheckpoint` runs behind the rewrite so a
  restore cannot address a stale position; the recap chain's middle rung
  is the rolling summary from `summaries.d`, offered under
  `summaryRecapPrefix` when a live summary fails)
- agent.py `CompactionState` -> `source/summaries.d` (`SummaryState`: every
  10 completed turns the recent turns are summarized into a rolling
  entry, the whole thing gated by `proactive_summaries` in config; past 5
  entries the oldest half folds into one through the merge prompt and is
  dropped when the fold fails, so the bound holds either way; the joined
  text is capped at 2048 tokens' worth of characters, stands between a
  failed live summary and the static marker in the recap chain, is
  counted by `/status` as `checkpoints: N`, and survives `/clear` with
  the session)
- `config.py` (XDG_CONFIG_HOME, upstream runtime dir) -> `source/config.d` (profiles done: `[profiles.NAME]` tables parse and validate
  against the reference's allowed key set with its error wording, `active_profile` in either file, `--profile` beating both at startup
  through `resolveProfile`, project profiles unable to name `base_url`/`api_key`, and `effectiveLlm` overlaying the chosen table on a
  `llmSnapshot` of the config's own keys so a switch and the startup path run the same stack)
- agent.py `run_input_script` and its one-shot decision block ->
  `source/app.d` (`runInputScript`, gated by `--oneshot-commands` and the
  `oneshot_commands` config key): a task whose first line names a command
  runs line by line through the handlers the prompt uses, and only the last
  step that produced output reaches stdout, so a pipe sees one answer; what
  a step says on the way there (a custom command's status, its stderr, a
  refusal a later line supersedes) goes to stderr. A step that stops ends
  the script, a failed turn ends it with no answer, and the exit code is 1
  for a failed last step, 2 for a turn cap reached, 0 otherwise. Without
  the flag a script-looking task is said on stderr and stays a plain prompt.
- `fmt.py` + `repl_ui.py` -> `source/ui.d` (wordmark reflected on its horizon, context gauge, tool call/result lines, left bar, color contract done and the wordmark gradient animates in place (`MBAETE_ANIMATIONS` gates it); the answer is source-highlighted by `source/markdown.d` at the window's width minus the bar (the reference's markdown lexer, dark theme and word wrap, one escape per token; a fence's language runs its code through the reference's lexer catalog in `source/codelex.d`, where text, python and zig come back token by token and any other language keeps the fence's own color); the request spinner is in `source/spinner.d`; Tab completion landed in `source/completer.d` -- slash commands, `$skill` mentions, the `!` names, the dir args and the `@file` prefixes are all done; the line editing, ^R, recall and multi-line input it sits on are in `source/lineedit.d`, and the `$` boundary it reuses already lives in skills.d)
- `prompt_toolkit` line editing + `repl_ui.py` interrupt rules -> `source/lineedit.d` (the raw-mode editor behind the prompt: the cursor moves over whole characters, ^A/^E/^K/^U/^W edit around it, Up and Down walk `input_history` (500 lines, runtime dir), ^J and Shift+Enter's two encodings start a new line, and ^R searches that history with a `(reverse-i-search)` marker -- the newest match takes the line, ^R again steps back, ^G or Escape puts the draft back. A key that arrives with an Escape sequence waits for the read that asks for it instead of being eaten by it. Tab hands the line to `source/completer.d` and takes back what it found. Ctrl-C abandons half-typed text; on an empty prompt with a conversation behind it the first press asks and the second one leaves)
- `completer.py` -> `source/completer.d` (what Tab offers: a line opening with `/` completes its command, a line opening with `!` the name behind it while no space has been typed, and once a space has settled the name the argument's own type completes next -- `/model` against the ids the catalog cache holds, `/reasoning` against the levels and the revert mark -- then a `$skill` mention at the end completes against the discovered catalog; one candidate takes its place and several put their shared prefix in first; when no more can be typed the candidates stand under the line, clipped to the terminal so a row never wraps, and the next key clears them with the rest of the drawing; a `dir_path` argument and an `@file` mention complete the path the text
  names, read out of the directory it points at after a leading `~`
  expands, with only the last segment replaced so the marker and the
  directory in front of it stay in the line, directories alone for the
  argument, and a directory that is absent or unreadable offering
  nothing; `findFilePrefix` holds the boundary the `@` marker sits on,
  which is the word boundary `isWordByte` in `skills.d` already draws)
- `fmt.py` `llm_spinner` -> `source/spinner.d` (phase-cycling spinner on stderr while a request waits: six verb/color/frame phases walk the clock at 3/8/15/25/40s, the label's parenthesized tail survives every verb, an elapsed timer sits beside it; a redraw thread at `spinnerRefreshHz` while the request is in flight, no-op when stderr is not a terminal, `stop` safe on a turn that threw; the label is `Thinking (turn n/max)` from `runTurns`)
- `input_commands.py` + `input_dispatch.py` -> `source/input.d` (the registry and the parser behind the prompt: `parseInputLine` takes the first line as the command and everything under it as its argument, so a command can be handed a whole block; `!! <command>` runs a shell and prints, with no model involved; a line opening with `!` and a name parses as a custom command (`isCustom`) for the runner to resolve, a bang with a space after it staying plain text; `/clear` and `/new` drop the conversation, the scratchpad, the checklist, the checkpoints and the file guard, and take the resume file with them; `/status` and `/tools` report the session as it stands; `/help` builds its listing from the registry so the two cannot drift; `/model` and `/reasoning` change what the session sends -- a listing or a show when there is no argument, a plain set when there is one, and a `-` that puts the previous value back -- with the model matched case-insensitively against the catalog and an unknown id or level refused with the list it was checked against; and a name the registry does not have is refused with the reference's wording instead of being passed on as a task; `/add-dir`, `/add-dir-ro`, `/extend`, `/copy`, `/save`, `/unsave`, `/restore` and `/compact` are registered the same way, the two dir commands carrying an `argType="dir_path"` that `completer.d` completes against the directory the argument names; a flag a command takes rides `CommandOption` and `/help` prints it under the command, which is where `/model --fav [ID]` and `/compact --drop` show; `/learn` runs the model on a fixed prompt: `learnPrompt` in `input.d` (the reference's LEARN_PROMPT, its paths swapped to `.mbaete/`) is the turn's user message, dispatched in `app.d` on the normal turn path so the echo still shows the typed line and `appendHistory` rows the answer as `/learn`, a one-shot script running it the same way; `/btw` is the one command that answers apart from the session: `runSideTurn` in `app.d` forks the history and runs on a fork carrying its own copy of the scratchpad, checklist and file guard with fresh checkpoints (`FileAccessTracker.clone`) and no rolling summary, so the answer prints in place with no history row and no continue file behind it, a prompt that is not a terminal refuses it with the reference's wording, and Ctrl-C mid-turn says `/btw aborted; your conversation is unchanged.`; `/continue` runs the loop again over the history as it stands with no new user message and rows the answer as `(continued)`; both are `replOnly`, so a one-shot script refuses them by name; `/profile` is the one config-backed command: no argument lists the `[profiles.NAME]` tables with the one in force marked, a name switches to it (the table's keys laid over the config's snapshot and applied to the model, budget and sanitizer for the turns after), `-` reverts to what startup resolved, an unknown name is refused with the available list, and it is not `replOnly` because a one-shot script may pick a profile too; `/init` runs passes of its own rather than one turn: `initPrompt` opens on `platformLabel` (uname: OS, machine, release) and asks for workflow, conventions and commit style, `initEnrichPrompt` trims the findings, `initWritePrompt` fixes the `## Workflow` / `## Conventions` / `## Commit & Pull Request Guidelines` structure, `runInitPasses` in `app.d` clears the conversation first, runs the three in order with one retry on the reason `validateAgentsMd` gives, rows each pass as `/init pass N`, and reloads the instruction files into the live system prompt so the file it wrote reaches this session; it is not `replOnly`, so a one-shot script runs it the same way and keeps only the last answer; `isCommandScript` decides
  whether one-shot input is a script (the first non-blank line names a
  slash command or a bang command, and a `!!` line stays plain text), and
  `CommandInfo.replOnly` carries the mode bit a script reads through
  `replOnlyCommand`/`replOnlyText`, set for `!!` and `/copy`)
- `simplify.py` -> `/simplify`: the prompts, lens table and report text
  live in `source/input.d` (`simplifyReviewerSystem`, `simplifyLenses`,
  `simplifyMainPrompt`, `trimSimplifyReport`), the orchestration in
  `source/app.d` (`prepareSimplify` runs the three reviewers as
  `ReviewerJob` threads over a read-only schema cut and fresh
  scaffolding, `ReviewerBoard` retitling one spinner, then the composed
  prompt rides the normal turn path under the `/simplify` label); the
  shared pieces it added are `TurnView.quiet`/`onEvent`
  (`source/ui.d`), `Spinner.setLabel` (`source/spinner.d`),
  `ToolContext.allowedTools` + `toolDenied` (`source/tools.d`),
  `LoopExtras` cancel plumbing (`source/app.d`) and the `SecretShield`
  registry lock (`source/secrets.d`)
- `loops.py` -> `source/loops.d` (the registry and the interval
  grammar: `LoopRegistry` carried on `ToolContext`, `parseLoopArgs`
  taking the compact `1h30m` or the plain `every hour` / `half an
  hour` / `5 minutes and 30 seconds` inside `5s`..`24h` with a 10m
  fallback, `formatLoopDuration`, `loopTag`/`loopPromptPreview`/
  `loopErrorText`/`clipTo`, the warn-at-three/cancel-at-six policy in
  `applyFailure`, and the `/loops` table; the command rows live in
  `source/input.d`, the firing in `source/app.d`:
  `runLoopIteration` forks fresh per-iteration state over a copy of
  the history and reports the turn cap through `LoopExtras`,
  `fireLoopIteration`/`fireDueLoops` run what is due between commands
  behind `LineReader.readTimeoutMs` (`ReadEnd.timedOut` in
  `source/lineedit.d`), the register path refuses a non-tty session
  whose line read has no deadline, and `runLoopScript` runs the
  one-shot cadence answers-to-stdout with SIGINT and SIGTERM handlers
  installed and restored around it)
- custom `!name` commands (`_repl_run_custom_command` / `discover_custom_commands` in `agent.py`) -> `source/customcmd.d` (`runCustomCommand`, `discoverCommands`): the name past the bang is checked against `[a-zA-Z0-9_-]+` before the global commands directory opens, then four tiers pick the file (exact name then stem, executable then text), a tie in the first non-empty tier refused as an ambiguity and a match that is neither executable nor text reported as `command not executable`; a script runs `[path, base_dir] + [arg]` with the project root as its working directory, the model id in its environment when set and a 30s deadline it is SIGKILLed past, its stdout the next user message and its stderr relayed with the streams kept apart so a progress note never becomes the injected text, a text file inlined with `$1`/`$@` for the argument; what came back is fit to the context that is left (`fitReserveBytes` past `estimateBytes`, `not enough context headroom...` when none is) before `[!name] output:` / `[!name] inline: <path>` prints in place of the echo and the transcript rows the turn as `[!name] <raw>` through `appendHistory`'s label; discovery feeds Tab through `completer.d`, and the same runner drives `!name` in a one-shot script
- `tokens.py` (tiktoken) -> `source/tokens.d` (real cl100k: the reference's
  pre-tokenizer pattern walked by hand, byte-pair merges in rank order
  through a min-heap, vocabulary compiled in from
  `data/cl100k_base.tiktoken`; `encoderIsFallback = false`);
  `truncateToTokens` cuts on a token boundary and decodes the cut with
  U+FFFD like the reference, `ui.d` line clips take the new
  `truncateBytes`, and an over-budget tool result keeps 40 counted
  tokens (`toolResultKeepTokens`) instead of 160 bytes; instruction
  admission stays advisory until its budget ports
- `secrets.py` -> `source/secrets.d` (SecretShield: 26 built-in credential
  shapes plus `[[encrypt_secrets_patterns]]`, an HMAC-SHA256 fake that keeps
  the token's prefix and length, a provenance registry so only ciphertext
  this session emitted is reversed on the way in, the response cache off
  while a shield is up, key from `--encrypt-secrets-key` /
  `MBAETE_ENCRYPT_KEY` / a fresh 256-bit one dropped at run end;
  `--no-encrypt-secrets` beats every source, a key implies the feature,
  and the environment outranks the config file. The two
  entropy-heuristic shapes are not ported, and the report and reviewer
  paths that consume the key wait on those tools)
- `model_prefs.py` -> `source/modelprefs.d` (favorites and recents per
  endpoint in `models.toml` beside the config file: `toggleFavorite` runs
  off `/model --fav [id]` with the reference's messages, the file is
  rewritten atomically with a malformed one set aside as `.bad`, recents
  hold the last 10 switches, and `preferredFor`/`completionPool` feed
  `/model` completion; the provider key is `apiBase` because this port
  has no provider names, and `formatModelListing` ranks the rows
  favorites-star then current then recents)
- Deferred: `a2a_*`, `acp_server`, `audit.py`, metaskills (starlark-go), sandbox (AgentFS/nono)
- `mcp_client` -> `source/mcp.d` (stdio, streamable-HTTP and SSE transports done: config gate, handshake, namespaced calls, `.mbaete/mcp.json` + `--mcp-config`, spill-to-file, roots, schema flattening; the SSE one, `McpSseConnection`, holds one long-lived GET through curl's
  multi interface and POSTs each message at the endpoint the stream
  announces, resolved against the SSE url, with the stream pumped only
  while a request waits on it; an undeclared url transport tries
  streamable HTTP first and SSE behind it, each through the handshake,
  and both failures travel together when neither answers). Roots: the handshake advertises `listChanged` only when roots exist at startup (frozen in `connectAll`, mirroring the reference), and `addRoot` notifies connections only while advertising -- `/add-dir` reaches the servers through it
- `skills.py` (SKILL.md progressive disclosure) -> `source/skills.d`: discovery precedence, system-prompt catalog, `use_skill`, `$name` mentions, `--no-skills`/`--skills-dir` done; `skills_cli.py` installer -> `source/skills_cli.d` (`mbaete skills add|delete|list`, dispatched in `app.d` before the task parser): the three directories as skills.d lays them out (project runtime dir, global config, `library/skills` staging), a URL shallow-cloned with `--depth 1` under a 120s deadline into capture files so git can never fill a pipe, `--global` staging a URL into the library while a name installs from it, `--as`/`--ref`/`--force` and the inline `url#ref`, symlinks refused on the cloned tree and inside every candidate before a byte is read, a path component check before anything is named, staging beside the destination so the move is atomic, and `.origin.toml` provenance for a staged collection; metaskills deferred
- `tracker.py` (read-before-write guard) -> `source/tracker.d`: `FileAccessTracker` records reads/writes and refuses an overwrite of an unread file, wired into read_file/read_multiple_files/write_file/edit_file/delete_file with `--no-read-guard`/`no_read_guard`; batch reads stage per file and fold in through `absorb` only when the section is emitted
- `view_image` -> `source/tools.d` (+ `source/app.d`, `source/provider.d`): resolve like any read, refuse a non-image extension against the MIME map (png/jpg/jpeg/gif/webp/bmp), empty and >20MB files, then park a base64 data URL on `ToolContext.images`; the loop folds a batch's stash into the history as one `[image]` user turn (questions joined, or the describe default) and clears it. `read_file` on an image names view_image instead of the binary check; a request-shaped refusal (400/422) with images attached strips the payload once and resends the same view — a pending image is replaced by the explanation first, a 413 stays with the context sizing; requests carrying image content bypass the response cache so no base64 lands in the DB
- `snapshot.py` -> `source/snapshot.d`: save/restore/cancel/status on a `SnapshotState`; explicit checkpoints key off a tool_call_id marker in the history (sibling results of the same batch are skipped), implicit boundaries are the newest user message or prior restore; non-read-only tools dirty the scope and restore is refused unless forced (the 11 read-only names include view_image/decide for forward compat); the splice runs through a boxed message array (`ToolContext.messagesBox`, escaped via a `@trusted` boxAddressOf in app.d since -preview=safer bans `&local`); the restore's own tool-result message carries the id so the next scope skips past it (the recap itself carries none, since strict providers reject an assistant message with tool_call_id and no tool_calls); history capped at 10 entries, summaries trimmed to 1200 chars for prompt injection under a 6000-char budget, cached until the next restore; the REPL commands ride the same state -- `/save` pins by message count with a generation guard (`saveAtIndex`), `/restore` collapses through a model recap delegate that runs on a by-value provider copy (512 tokens, temperature 0, excerpt capped at 8000 chars, any failure falls back to the placeholder line), `/unsave` cancels and reads the label back off the JSON answer
- command tools (`run_command`/`run_shell_command`/`run_python`) -> `source/command.d`: normalize rules (argv passes, a JSON-stringified argv string parses back, a plain string runs under the shell in full mode or splits into argv when it has no shell metacharacters, otherwise the Wrong/Right refusal), whitelist/unrestricted PATH resolution (`resolveCommands` refuses a workspace-local executable), hand-rolled fork/setsid/execv child with a CLOEXEC exec-error pipe, poll-deadline capture with escape strip -> CR collapse -> control strip, 1MB retained cap spilling through `mcp.saveLargeOutput`, background slot cap 8 with lazy `WNOHANG` reap, timeout tree-kill `kill(-pid, SIGKILL)`; `--commands all|none|<list>` in `cli.d` (`ask` -> CliError), availability gates + mode-conditional schemas + aliases in `tools.d`, storm window in `loopguard.d`; deviations: no net_jail, command policy/approval or cancellation, no venv PATH stripping, no `tool_meta` exit-code trace, run_python gated on unrestricted only (the reference also wants a python interpreter and a >=100k context), no cursor-emulation terminal (the capture truncates on raw retained bytes instead); `/copy` rides the same file: `copyToClipboard` tries pbcopy, then wl-copy, then xclip through a piped child with a 5s deadline and tree-kill on timeout
- `goal.py` -> `source/goal.d` (`GoalState` on `ToolContext.goal`,
  reached through `goalOf`'s const cast: `GoalRecord` + `toJson`, the
  four prompts, `recapText`, `summaryLine`/`statusBlock`,
  `budgetGateDecision`, the `complete_goal` handler and `handleGoal`,
  which parses one `/goal` argument against `goalLocalSubcommands` and
  returns a `GoalOutcome`; the six recap spellings sit in
  `droppableUserPrefixes` in `source/context.d` so `dropMiddleTurns`
  keeps a recap of what the dropped middle was working toward). The
  loop side is in `source/app.d`: `raiseGoalTurnCap` lifts 200 to 500
  once per goal and `teardownGoal` gives it back (`/extend` clears the
  saved cap so the user's own stands), `chargeGoal` bills every request
  `prompt_tokens - cached_tokens` with a byte estimate when the gateway
  reports no usage (`estimated = true`, the values arriving through
  `optField` in `source/provider.d`), and `runTurns` rearms continuation
  on a new user message, spends the last turn on a final-attempt
  prompt, nudges a tool-less reply once per goal (budget wrap-up first,
  continuation after, a second plain-text reply recorded as the
  blocker), and answers `Goal completed.` when the tool closes it.
  `source/tools.d` gates every call once the budget is gone to the
  allowlist plus `complete_goal`, `setGoalTool` puts that tool on the
  session's one schema list, and `/btw` and loop forks start with a
  fresh goal and no goal tool.
- Deferred tools: trash fcntl locks (single-threaded REPL for now)

## Working rules

Before modifying code, read the sections above plus README.md,
CHANGELOG.md and the git history of the files involved, and preserve any
user modifications already in the tree.

- Prefer the smallest correct change: no unrelated refactoring, no
  speculative abstractions, no dependency a stdlib or hand-rolled
  solution already covers. Trace callers before changing an interface
  and preserve existing behavior.
- Every behavioral change needs a justification and a check that runs:
  never weaken a test, suppress an unexpected failure or match errors
  generically to skip one. Report which checks actually ran, and
  distinguish environmental limits from implementation defects.
- Treat external input as untrusted: validate paths and redirects,
  never build a shell command by concatenating untrusted text (the
  command tools parse argv for that reason), and never swallow an
  error that changes what the user sees.
- Update CHANGELOG.md and README.md when public behavior, the CLI
  surface or build requirements change; never document behavior that
  is not implemented and verified.
- Git: never force-push, never reset or stage unrelated files (runtime
  residue such as `.swival/` stays untracked), commit only a complete
  slice with its gates green (`dub build`, `dub test`, `dub lint`,
  `dub build -b release-nobounds`); the human pushes.
- Attribution: identify yourself honestly, never impersonate a
  maintainer; no AI `Signed-off-by` and no `Co-Authored-By` - AI
  involvement goes in an `Assisted-by: <agent>:<model>` trailer when
  attribution is wanted. The human owns the change and reviews every
  line of it.
- Review requests: classify findings `BLOCKING` / `HIGH` / `MEDIUM` /
  `LOW` / `INFO` with file references and evidence, and state which
  checks were executed.

## Conventions
- No upstream references in code (names, paths, comments): runtime dir `.mbaete/`, project config `mbaete.toml`.
- No magic strings or numbers: named constants for env vars (`MBAETE_ENCRYPT_KEY` when secrets land), tool names, cache paths.
- Doc comments: terse `///`; multiline blocks use `/++ ... ++/` (DDoc).
- Terminal display: text from files, the model, or config passes
  `stripControls` before printing (`ui.d` formatters and every `error:`
  line go through it); text the runtime generates itself need not.
  Session writes (transcript, resume file) are best-effort — a failure
  warns on stderr and never takes down a run that already has its answer.
- Structs by value for data; classes only where polymorphism/identity needs reference semantics (GC default, or malloc/free when nogc).
- Tests: inline `unittest` blocks with `@("name")`; run via `dub test`.
- Verify writes landed: after an edit/write tool result, check `stat -c '%y'` + grep; if the file is unchanged, redo it via a shell python heredoc.
- GC tuning is runtime: `--DRT-gcopt=minPoolSize:16 profile:1` (see dunjs docs/gc-tuning.md).
- Version bumps: patch only for small changes; move the minor (0.y) only for big feature releases; CI, tooling and docs land without a bump.

## License
mbaete is Apache-2.0; the vendored reference is MIT (compatible). The MIT attribution
for ported code lives in ACKNOWLEDGMENTS.md, referenced from LICENSE.

## Extra references
- bounded-array gist (nogc fixed-capacity buffer, MIT): https://gist.github.com/kassane/ff9b05c2a5b3fa7d8a6ae30881dac08a. Vendor `source/bounded_array.d` when REPL history/session slicing lands (needs drop-oldest eviction, which the raw type lacks).
- LDC + ASan: https://johanengelen.github.io/posts/2017-12-25-ldc-and-addresssanitizer/ ; fuzzing: https://johanengelen.github.io/posts/2018-01-14-fuzzing-with-ldc/
- Author's LDC build conventions (dunjs): build.md/dev.md under .claude/commands, docs/research/advanced-d-llvm-evaluation.md, docs/gc-tuning.md. PGO and `--ir2obj-cache` recipes there; trap: `--mcpu` with an empty feature list is broken (ldc#4919).
