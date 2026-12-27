# Changelog

## Unreleased

Added:

- `/init` (`source/input.d`, `source/session.d`, `source/app.d`): scan
  the project and write AGENTS.md. The conversation goes first, then
  three passes over fixed prompts -- the scan (a platform line read off
  `uname`, then workflow commands, conventions and commit & PR style),
  a trim that keeps every workflow command and commit rule while cutting
  conventions that only appear once, and the write with the exact
  `## Workflow` / `## Conventions` / `## Commit & Pull Request
  Guidelines` structure. `validateAgentsMd` checks what the write left
  and quotes its reason into one retry pass, every pass that answers is
  rowed in the transcript as `/init pass N`, and the instruction files
  are then re-read into the live system prompt so the new file reaches
  this session -- with the reason it could not when it does not. A
  one-shot script runs it the same way and keeps only the last answer.

- `/simplify` (`source/input.d`, `source/app.d`, `source/ui.d`,
  `source/tools.d`, `source/spinner.d`, `source/secrets.d`): three
  read-only reviewers run in parallel over their own copies of the
  session state -- fresh scratchpad, checklist and file guard, schemas
  cut to the read-only tools, no snapshot or rolling summary -- each
  with a quiet view feeding one spinner that shows all three live.
  Their prose reports are trimmed to the cap on a codepoint boundary
  and become the one turn the session then runs, which inspects,
  edits, validates and answers under the `/simplify` transcript label.
  Ctrl-C raises a shared cancel flag the reviewers read at their turn
  boundary and the batch aborts with `interrupted, simplify aborted.`;
  a reviewer that throws comes back as unavailable advice instead of
  failing the command.

- `/loop`, `/loops`, `/unloop` (`source/loops.d`, `source/input.d`,
  `source/app.d`, `source/lineedit.d`, `source/tools.d`): recurring
  prompts on a cadence. `/loop <interval> <prompt>` takes `5s`..`24h`
  in the compact form (`1h30m`) or the plain one (`every hour`,
  `half an hour`, `5 minutes and 30 seconds`), a prompt with no
  interval falling back to 10m, and a slash or bang body is refused
  with the wording the command documents. A registration fires its
  first iteration at once, an interval under 60s warns it will fire
  often, and the table holds four loops at most. The registry sits on
  the session (`LoopRegistry` on `ToolContext`) and fires between
  commands while the prompt waits: the idle read carries a deadline
  (`readTimeoutMs`, a 250ms floor) and every due iteration runs on the
  main thread in registration order on its own fork -- fresh
  scratchpad, checklist, file guard and checkpoints over a copy of the
  history, with no history row and no continue file behind it. A
  failure warns on the third in a row and cancels on the sixth, a
  success prints the answer and clears the streak; `/loops` prints the
  table, `/unloop <id|all>` drops entries, and `/clear` cancels them
  all with the count. In a one-shot script `/loop` runs the cadence
  itself -- answers to stdout, progress to stderr, `[loop iter N]`
  per iteration -- and stops cleanly: Ctrl-C between iterations (a
  second within 2s exits), SIGTERM after the iteration in flight, a
  second SIGTERM with exit status 143.

- `/goal` (`source/goal.d`, `source/input.d`, `source/tools.d`,
  `source/context.d`, `source/provider.d`, `source/app.d`): an
  objective the session keeps working on until it is done. Setting one
  (`/goal <objective>`, `/goal replace <objective>`) raises the turn
  cap from 200 to 500 for as long as it lasts, puts `complete_goal` on
  the advertised tools and runs the start prompt as that turn's
  question; `/goal` alone prints the record, `/goal pause` and
  `/goal resume` move it, and `/goal clear` drops it along with the
  tool and the raised cap. While one is live a reply with no tool call
  earns a continuation prompt instead of ending the turn -- one nudge,
  a second plain-text reply recording the blocker -- the turn a goal
  gets last says so before it is spent, and a budget that runs out asks
  for a wrap-up and then refuses every tool but the read-only ones and
  `complete_goal`. Each request charges `prompt_tokens - cached_tokens`
  with a byte estimate when the gateway reports no usage
  (`usage_estimated`), and `/status` prints the record. An overflowed
  request keeps a recap of what it is working toward when the middle
  turns go, forks (`/btw`, a loop iteration) run with a fresh goal and
  no goal tool, and `/extend` hands the cap back to the user.

Fixed:

- An interrupted request forgets the socket it shut: curl closes that
  fd on the way out and the kernel hands the number to whatever opens
  next, so holding it let a later Ctrl-C shut an unrelated descriptor.

## 0.4.2 (2026-12-22)

Added:

- `/profile` (`source/config.d`, `source/cli.d`, `source/input.d`,
  `source/app.d`): named LLM profiles from `[profiles.NAME]` config
  tables, validated against the reference's allowed key set with its
  error wording (unknown key, wrong type, bad `reasoning_effort`
  level), `active_profile` in either config file and `--profile` on top
  of both, project profiles unable to name an endpoint or key the same
  way top-level project keys cannot, and the chosen table's keys
  overlaying the config's own so a profile that names only a model
  still runs on the config's endpoint. `--list-profiles` prints the
  listing and exits (lines to stdout, the empty-catalog note to
  stderr), an unknown name at startup fails the run with the known
  list, and `/profile` lists, switches (`profile: / model: /
  endpoint:` lines), reverts with `-` to what startup resolved, and
  refuses an unknown name with the available list.

- `/btw` and `/continue` (`source/input.d`, `source/app.d`,
  `source/tracker.d`): the two commands that reach the model without
  joining the conversation. `/btw <question>` answers off to the side:
  the history is forked, the fork runs on its own copy of the scratchpad,
  checklist and file guard with fresh checkpoints and no rolling summary
  of its own, the answer prints in place, and nothing lands in the
  history, the transcript or the continue file. Ctrl-C mid-turn says
  `/btw aborted; your conversation is unchanged.`, and a prompt that is
  not a terminal refuses it. `/continue` says `continuing agent loop...`
  and runs the loop again over the history as it stands with no new user
  message, rowing the answer as `(continued)`. Both are refused in a
  one-shot script the way the reference's REPL-only commands are.

- `/learn` (`source/input.d`, `source/app.d`): the command that reviews
  the session and keeps what it learned. It runs the session over a fixed
  prompt in the reference's own words, with its paths pointing at
  `.mbaete/memory/MEMORY.md`, asking for concrete mistakes, confusions
  and surprises with tools, commands, APIs or syntax and for nothing
  transient to be filed. The turn goes through the normal path with its
  tools, so the model can read the notes and write what is new, and
  saying there is nothing worth noting is an answer like any other. The
  typed line is what the echo shows, the history rows the answer as
  `/learn`, and a one-shot script runs it the same way behind
  `--oneshot-commands`.

- Auto-memory injection (`source/memory.d`, `source/session.d`,
  `source/app.d`, `source/cli.d`, `source/config.d`): the notes in
  `.mbaete/memory/MEMORY.md` ride the system prompt in a `<memory>` frame
  behind a standing `## Memory` note that tells the model to keep the file
  fed. The file parses into heading-delimited entries: a heading starts one,
  unheaded text at the top is an entry of its own, an
  `<!-- bootstrap -->` line immediately before a heading marks that entry
  for every request (the line itself is metadata, never content), and
  headings inside a fenced block do not count. Marked entries take a
  400-token budget first, then 400 tokens of the rest go to the entries the
  task ranks highest by Okapi BM25, five at most, ties broken by file order,
  an entry that overflows cut to the room left and dropped when the room is
  under 20 tokens. With no task the entries are taken in file order instead.
  `--memory-full` (config `memory_full`) injects the whole file in place of
  that pick, capped at 200 lines and then 8000 characters with a note where
  a cap bites; `--no-memory` (config `no_memory`) turns the whole thing
  off, the standing note included. A file that will not read or parse
  counts as absent rather than failing the run.

- `/compact` (`source/context.d`, `source/app.d`, `source/input.d`): the
  history itself shrinks, which no request does, since a fit only ever
  changes the view it sends. The tool results older turns left behind are
  cut to the size a request would cut them to, the newest two turns stay
  whole, and the answer reads `compacted: X -> Y tokens (Z saved)` in the
  reference's own words. With `--drop` the middle turns leave too, behind
  a model recap with the rolling summaries and then the static marker
  standing in when it yields nothing, written back into the session the
  way the overflow path writes it into one request. The checkpoints lose
  their index behind the rewrite, so a restore cannot address a stale
  position.

- Tab completes paths (`source/completer.d`, `source/skills.d`): a
  `dir_path` argument on `/add-dir` and `/add-dir-ro` lists the
  directories of the path typed behind it, and an `@` mention lists the
  files and directories behind it, both read out of the directory the
  text points at after a leading `~` expands. Only the last segment of
  the path is what a candidate replaces, so the marker and the
  directory in front of it stay in the line, and directories alone are
  offered to a directory argument. A directory that is absent or
  unreadable offers nothing rather than an error, and a completer never
  raises. The boundary an `@` marker sits on is the word boundary the
  `$skill` marker already uses, so an address in prose is not a
  mention.

- One-shot command dispatch (`--oneshot-commands`, `oneshot_commands` in
  config, `source/app.d`, `source/input.d`): a task whose first line names
  a slash command or a `!name` runs as a script, one line at a time
  through the handlers the prompt uses, instead of as a prompt. Only the
  last line that produced output is printed, on stdout, so a pipe sees one
  answer, and what a step says on the way there (a custom command's status,
  its stderr, an error a later line supersedes) goes to stderr. A `!!` line
  never counts as a script, and the commands the prompt keeps for itself
  (`!!`, `/copy`) are refused by name. A step that stops ends the script and
  a failed turn ends it with no answer; the exit code is 1 for a failed last
  step, 2 when the turn cap is reached, 0 otherwise. Without the flag a
  script-looking task is treated as plain text and the run says so.

- Custom `!name` commands run from the prompt (`source/customcmd.d`,
  `source/input.d`, `source/app.d`): a line opening with `!` and a
  name resolves against the global commands directory in four tiers,
  exact name then stem, executable then text, a tie inside a tier
  naming both files as an ambiguity. A script gets the project root
  as its first argument, the typed argument as its second, the
  project root as its working directory, the model id in its
  environment and thirty seconds; its stdout becomes the next user
  message, its stderr is relayed with the streams kept apart, and
  what it produced is cut to the context that is left before it is
  injected. A text file is inlined instead, its `$1` and `$@`
  standing in for the argument, and the line shows as
  `[!name] output:` or `[!name] inline: <path>` where the echo would
  have been, with the transcript rowed `[!name] <line>`. Tab after a
  `!` offers the names the directory holds.

- A fence's language colors the code inside it (`source/codelex.d`,
  `source/markdown.d`): the lexer catalog's rules for text, python
  and zig run over the block, so a keyword, a name or a number comes
  back in the theme's color where the reference colors it, and a
  token the theme leaves unstyled joins the plain run around it.
  The rules carry over as the catalog spells them, cut to fit a line
  and rejoined, with a pattern the reference only tries at the
  cursor gated the same way, so every token opens its own run even
  beside a neighbor of the same color. A language no lexer answers
  to keeps the one yellow run the fence already gave it.

- `--color` and `--no-color` join the color contract (`source/cli.d`,
  `source/ui.d`, `source/spinner.d`, `source/app.d`): forcing opens
  ANSI on stderr even into a pipe, beating NO_COLOR the way the
  reference's console does while a dumb terminal still wins, and
  disabling silences every stream. A forced pipe also opens the
  spinner and the banner the way the reference's terminal check does:
  spinner frames keep redrawing, the banner writes once, static,
  because animations still need a real terminal. The pair refuses
  itself with the reference's wording, naming whichever flag came
  second first.

- The final answer is source-highlighted the way the reference
  prints it (`source/markdown.d`, `source/ui.d`): model text runs
  through the reference's markdown lexer and dark ANSI theme behind
  the left bar, so headings, fences, quotes, lists and links carry
  color while the words stay plain, wrapped at the window's width
  minus the bar. The rules, the style of every group and the word
  wrap are the reference's, one escape per token with plain runs
  bare, so a piped oracle and this port agree byte for byte.

- The wordmark's gradient animates (`source/ui.d`): twelve frames
  sweep the red-to-gold ramp along the wordmark and its reflection
  in place, one every 16ms, settling on the banner that stays. The
  last frame is the static banner byte for byte, so a non-terminal,
  a NO_COLOR run or `MBAETE_ANIMATIONS=0` writes it once with no
  escapes at all.

- URL-backed MCP servers reach an SSE server (`source/mcp.d`): a
  long-lived GET carries the stream down while each message goes up
  as its own POST at the endpoint the stream announces, resolved
  against the SSE url; the stream is pumped through curl's multi
  interface whenever a request waits on it, so a reply that lands
  early waits in the socket. An undeclared transport is tried as
  streamable HTTP first with the SSE transport it deprecated behind
  it -- the reference's order -- each attempt run through the
  handshake, and when none answers both failures are reported
  together.

- `/model --fav` keeps favorites and recents (`source/modelprefs.d`,
  `source/app.d`, `source/provider.d`, `source/input.d`): `models.toml`
  beside the config file holds them per endpoint, `/model --fav [id]`
  toggles one (the current model when no id is given) and says which
  way it went, a save that fails is reported instead of claimed, and a
  malformed file warns, is set aside as `.bad` on the next save, and is
  otherwise left alone. The listing ranks favorites with a star first,
  then the current model, then recents in switch order, `/help` shows
  the flag, a switch records the recent, and Tab's `/model` pool leads
  with the same favorites and recents before the cached catalog,
  without a fetch.

- Token counts are real cl100k (`source/tokens.d`, `data/`): the
  reference's pre-tokenizer pattern is walked by hand (contractions,
  prefixed letter runs, digit runs, punctuation with trailing newlines,
  whitespace) and byte-pair merges run in rank order through a
  min-heap, with the vocabulary compiled in from
  `data/cl100k_base.tiktoken`, so `countTokens` is exact and
  `encoderIsFallback` is false. `truncateToTokens` cuts on a token
  boundary and decodes the cut with U+FFFD where it lands inside a
  character, line previews clip through the new `truncateBytes`, and an
  over-budget tool result now keeps 40 counted tokens instead of 160
  bytes.

- Old turns keep their own summaries (`source/summaries.d`,
  `source/app.d`): with `proactive_summaries` in config, every 10th
  completed turn summarizes the recent turns into a rolling entry --
  past five entries the oldest half folds into one, and is dropped when
  the fold fails so the list stays bounded either way. The joined text
  stands in for the recap when a live summary fails, ahead of the
  static marker; `/status` counts the entries as `checkpoints: N`, and
  they survive `/clear` with the session.

- Overflow refusals condense the request (`source/context.d`,
  `source/provider.d`, `source/app.d`): a non-2xx reply now carries up
  to 2000 stripped characters of its body in the error, and when that
  body reads like a context-overflow rejection the lowest-importance
  half of the middle turns drops behind a model-written recap (the
  static compaction marker when the summary fails) for one retry at the
  full budget. User turns pin, the leading block and three-turn tail
  stay, a tool call travels with its results, and the session history
  is never rewritten -- the recap rides in that request alone. Any
  other refusal keeps the quarter-budget retry it had.

- The prompt takes a batch of session commands (`source/app.d`,
  `source/input.d`): `/add-dir` and `/add-dir-ro` validate a path argument
  (empty, not-a-directory and filesystem-root refusals match the reference
  wording) and grant the directory to the write or read-only whitelist,
  announcing new write grants to connected MCP servers; `/extend` doubles
  the turn cap with no argument or sets it from a number, refusing anything
  under one; `/copy` sends the last assistant answer to pbcopy, wl-copy or
  xclip and reports what happened; `/save`, `/unsave` and `/restore` drive
  the snapshot checkpoints from the prompt -- pin, cancel, and collapse the
  conversation since the last boundary into a short model recap that runs
  cold and capped regardless of the session's own settings.

- The prompt switches model and reasoning effort (`source/app.d`,
  `source/provider.d`): `/model` lists what the server reports with the
  current id marked, switches to one of them matched case-insensitively
  against the catalog, and `/model -` puts the previous one back; an id the
  server does not have is refused with the models it does have. `/reasoning`
  shows the effort and its levels, takes one, and reverts the same way, and
  `reasoning_effort` in the config starts a session at a level. The effort
  rides each request only while it is not the default. The catalog is fetched
  once and read from its cache afterwards, which is what Tab completes
  against: `/model <arg>` offers the ids, `/reasoning <arg>` the levels and
  the revert mark.

- A request spinner (`source/spinner.d`) animates on stderr while the model
  thinks: the verb walks Thinking, Reasoning, Composing, Elaborating,
  Refining and Polishing as the wait runs, the glyph and colour change with
  it, and the elapsed clock sits beside it. It draws only when stderr is a
  terminal, and a turn that throws still takes its line away.

- Tab completes at the prompt (`source/completer.d`): a line opening with `/`
  completes its command, a `$skill` mention at the end completes against the
  discovered catalog, one match takes its place and several put their shared
  prefix in first. When nothing more can be typed the matches stand under the
  line with what they do beside them, clipped to the terminal so they cannot
  wrap, and the next key clears them away with the rest of the drawing.

- The prompt handles some lines itself (`source/input.d`): `/help` lists what
  the registry holds, `/clear` and `/new` reset the conversation and take the
  resume file with them, `/status` and `/tools` report the session, `/exit` and
  `/quit` leave, `/remember <fact>` files a convention, and `!! <command>` runs
  a shell and prints its output without asking the model. The first line of a
  multiline input names the command and the rest becomes its argument, and a
  name the registry does not have is refused rather than passed on as a task.

- The interactive prompt reads through a raw-mode line editor
  (`source/lineedit.d`): the cursor moves over whole characters, ^A/^E/^K/^U/^W
  edit around it, Up and Down walk back through `input_history` (500 lines in
  the runtime directory), ^J and Shift+Enter's two encodings start a new line,
  and ^R searches that history the way reverse-i-search does -- a
  `(reverse-i-search)` marker carries the query, the newest match takes the
  line, pressing ^R again steps back through the older ones, and ^G or Escape
  puts the draft back. A keypress that arrives alongside an Escape sequence
  waits for the read that asks for it instead of being swallowed with the
  sequence. Ctrl-C abandons half-typed text; on an empty prompt with a
  conversation behind it the first press asks and the second one leaves.

- `mbaete skills add|delete|list` (`source/skills_cli.d`) manages agent skills.
  `add <URL>` shallow-clones a repository and installs what it finds, or stages the
  whole collection in the library with `--global`; `add <name>` installs from the
  library, with `--global`, `--force` and `--ref` (a branch, a tag, a commit, or
  `url#ref`) alongside. A symlink anywhere in a candidate skill, or a name that
  could climb out of its directory, stops the command before it reads or removes
  anything, and a staged collection records the URL, ref and commit it came from.

- `/remember <fact>` files a convention in the project `AGENTS.md` under
  `## Conventions`: a duplicate is skipped however it is written, a file
  without the section gains one, and a missing file is created with it.

- Credential masking on the way to the provider (`--encrypt-secrets`,
  `source/secrets.d`): a GitHub PAT, an OpenAI or Anthropic key, an AWS or
  Slack token and two dozen more shapes are replaced by a fake that keeps
  the token's prefix and its length, so the model reasons about a
  plausible token and the provider never reads the real one. Only the
  ciphertext this session emitted is put back on the way in, so a
  token-shaped string the model invents passes through untouched; the
  history keeps the real values and the response cache stays off while a
  shield is up. The key comes from `--encrypt-secrets-key` or
  `MBAETE_ENCRYPT_KEY` (64 hex digits) and otherwise is a fresh 256-bit
  one dropped when the run ends. `--no-encrypt-secrets` sends them in
  the clear whatever the config says; a key from any source turns the
  feature on, and `MBAETE_ENCRYPT_KEY` outranks the config file.
  `encrypt_secrets`,
  `encrypt_secrets_key`, `encrypt_secrets_tweak` and
  `[[encrypt_secrets_patterns]]` configure it from the config file. The
  two shapes recognized by entropy rather than by shape are not ported.

## 0.4.1 (2026-12-09)

Added:

- `snapshot`: proactive context collapse — `save` sets an explicit
  checkpoint and `restore` replaces every turn since it (or since the
  newest user message / prior restore boundary) with a compact summary
  message, reporting turns collapsed and tokens saved. Any non-read-only
  tool dirties the scope and restore is refused unless forced; completed
  restores accumulate in history that is injected into the system prompt
  every turn, so summaries survive even when older turns are pruned from
  the request.
- `fetch_url`: GET an http(s) URL as markdown, text or html. Every hop
  of a redirect (at most 10) is validated before it is requested —
  scheme, hostname, and every address the host resolves to, with only
  the loopback a localhost name asks for allowed through — so a public
  page cannot bounce the walk inside the network. The body is capped at
  5MB, sniffed for binary content (media type, then null bytes), decoded
  through the declared charset, utf-8 and finally latin-1, and spilled to
  the runtime directory when it outgrows the output budget; every answer
  carries the untrusted-content header with the URL as its origin.
  HTML is stripped to readable text by a hand-rolled extractor (scripts,
  styles and svg dropped, block tags to line breaks, entities decoded);
  asking for markdown of an HTML page returns that text under a one-line
  note, since there is no markdown renderer here.
- `outline`: declarations with line numbers and no bodies, for a single
  file, a directory survey (entry points first, lockfiles and dotfiles
  and build dirs skipped, 20-file cap) or a batch that shares
  `read_multiple_files`' section envelope and byte budget. Nesting
  clamps to 1-3 and defaults to 2 for files, 1 for surveys.
- Two session-state tools: `think` records numbered scratchpad steps
  with revisions and branches — the mode is inferred from stray
  fields, a bad reference gets a corrected hint with the valid
  numbers, and a repeated error falls back to one minimal thought;
  `todo` keeps a 50-item checklist with add/done/remove/clear/list,
  exact-then-prefix-then-substring matching, duplicate skipping and a
  JSON-encoded-array unwrap. Both states live outside the message
  history, so request pruning never touches them.
- Batch reads (`read_multiple_files`): one call takes up to 20 requests,
  each with its own path and offset/limit/tail_lines, and returns one
  `=== FILE: ===` section per entry with per-file errors inline — the
  batch never fails as a whole. The header reports `files_succeeded`,
  `files_with_errors` and `batch_truncated`; sections past the output
  budget are dropped whole rather than clipped, and a dropped file's
  read does not satisfy the read-before-write guard (batch reads stage
  per file through the tracker's new `absorb` and fold in only when the
  section is emitted). Directories are refused instead of listed, and
  `read_files` dispatches as an alias.

Changed:

- REPL input typed while the model was working no longer locks the
  line: at the next prompt a half-typed fragment (the stale `/` or
  `tab` that used to sit un-eradible until Ctrl-C) is dropped with the
  driver's queue, while a whole line typed mid-turn is still asked as
  the next question.
- Error handling around the edges: a session transcript or resume file
  that will not write is reported on stderr instead of taking down a run
  that already has its answer; a config file that does not parse names
  itself; a provider that answers 200 with an error object reports that
  error's first line instead of a missing-choices key; CLI and
  instruction failures print through the same red error block as every
  other failure.
- Text from files, the model, or config is stripped of terminal control
  characters before display, so foreign output cannot rewrite the
  terminal. Task mode keeps raw bytes when piped.

- Stricter integer arguments: `offset`, `limit` and `tail_lines` reject
  fractional floats (2.5 is an error, not a silent 2) and counts past
  `long.max` clamp instead of wrapping negative. `read_file` reports a
  bad `offset` before a missing `file_path`, matching the reference's
  argument order.

Fixed:

- Model replies keep their UTF-8 bytes. The provider POST collects the
  response raw instead of through Phobos's `post()`, which transcodes a
  JSON reply that declares no charset as if it were ISO-8859-1 and
  turned every `—` in an answer into three mojibake codepoints; JSON is
  always UTF-8, so the bytes now reach `parseJSON` untouched.

## 0.4.0 (2026-12-04)

Added:

- MCP client over stdio (`source/mcp.d`): `[mcp_servers.<name>]` entries
  in the config spawn a server, complete the initialize handshake, and
  advertise their tools as `mcp__<server>__<tool>`. Calls route to the
  owning server with a 120s timeout, results reach the model under the
  `[UNTRUSTED EXTERNAL CONTENT]` header, and a server that crashes only
  loses its own tools (the rest answer with an error instead of blocking
  the run). Servers inherit a whitelisted environment (HOME, LOGNAME,
  PATH, SHELL, TERM, USER) so provider keys never reach them. Project
  `[mcp_servers]` loads only with `--mcp-project`, so a cloned
  repository cannot execute commands by default; `--no-mcp` or
  `no_mcp = true` skips all servers.
- Transient provider failures retry with backoff (`postWithRetry` in
  `source/provider.d`): 408, 409, 429 and 5xx are retried with
  exponential delay and jitter unless an interrupt abandoned the
  request.
- MCP streamable-HTTP transport (`source/mcp.d`): a server entry with a
  `url` connects over HTTP instead of spawning a process, carries the
  `Mcp-Session-Id` and `Mcp-Protocol-Version` headers, and re-handshakes
  once when a session goes stale. `sse` is declared but skipped at
  connect with a notice. `.mbaete/mcp.json` merges extra servers on
  every run and `--mcp-config FILE` replaces that lookup.
- Large MCP tool results spill to a file (`source/mcp.d`): a result
  above 20KB is written to `.mbaete/cmd_output_<hex>.txt` (10MB cap)
  and the model gets the path plus a 50-line preview instead of a
  truncated blob; stale files are swept at startup and exit.
- MCP schema flattening (`flatten_mcp_schemas` in the config, on by
  default): a nested input schema is rewritten to dotted properties on
  the way to the model and unflattened on the way back, unless a
  constraint would not round-trip.
- Workspace roots reach MCP servers that ask for `roots/list`
  (`workspaceRoots` in `source/mcp.d`).

- Skills (`source/skills.d`): a directory tree of `SKILL.md` packages
  is discovered in precedence order — the project's `.mbaete/skills/`,
  then `.agents/skills/`, then each `--skills-dir`, then the global
  `config.toml` `skills_dir` and `~/.agents/skills` — first name wins.
  The set becomes a `## Skills` block in the system prompt and a
  `use_skill` tool whose `name` enum lists it. Activating one returns
  its body (HTML comments stripped, cut at 20000 characters), the skill
  directory, and the supporting files that ship with it. A
  `$skill-name` in the newest user message activates those skills as a
  synthetic tool call before the request goes out. A skill outside the
  project joins the read roots only, so its body is readable without
  widening what can be written. `--no-skills` or `no_skills = true`
  skips all of it, and a project `mbaete.toml` cannot add skill
  directories.

- Read-before-write guard (`source/tracker.d`): `write_file` and
  `edit_file` refuse to replace an existing file the model has not read
  first, and `read_file` records what it showed. A file the model wrote
  or trashed itself stays writable, a new file needs no read, and a
  directory listing counts for nothing. `--no-read-guard` or
  `no_read_guard = true` turns the guard off.

Changed:

- Project `mbaete.toml` no longer supplies `base_url`, `api_key` or
  `cache_dir`: a cloned repository could otherwise redirect the
  provider request and receive the API key. `[mcp_servers]` still
  needs `--mcp-project`.

Fixed:

- Ctrl-C at an idle prompt no longer repeats `interrupted`
  (`source/app.d`): an interrupted read left stdin's error flag set,
  so every later read threw without blocking. Ctrl-C during a tool run
  now also stops before the next request instead of sitting unnoticed
  until an unrelated error reported it.

## 0.3.1 (2026-12-01)

Added:

- Instruction files (`loadInstructions` in `source/session.d`): a run
  picks up `CLAUDE.md` from the project root, `AGENTS.md` files from the
  user config directory, `~/.agents/AGENTS.md`, and every project
  `AGENTS.md` from the root down to where the run started, general to
  specific. Project rules arrive in a `<project-instructions>` block;
  conventions share one `<agent-instructions>` block with a comment
  naming each owner and path, earlier owners keeping their room first.
  Files load whole or refuse the run (1 MiB per file, 4 MiB combined);
  a file that cannot be read is reported on stderr and treated as
  absent, and comments inside the files are stripped. `--no-instructions`
  or `no_instructions = true` skips all of it. The reference weighs the
  rendered block against a token budget derived from the model window,
  but treats that weighing as advisory whenever the estimate is the byte
  fallback, which is the only estimator here.
- Interrupt keys in the interactive session: Ctrl-C stops a running
  turn, including a request waiting on the model (the socket it is
  blocked on is shut down, so the turn fails fast), leaving a dim
  `interrupted` line and writing state to `continue.md`; at an idle
  prompt it abandons the line being typed and asks again. Esc then
  Enter abandons the line too. Ctrl-D stays the only quit, and the
  header now says so.
- `--version` / `-v` prints `mbaete 0.3.1` and exits.

## 0.3.0 (2026-11-30)

Added:

- Terminal presentation (`source/ui.d`): a session opens with the
  ramped wordmark standing on a dim horizon, reflected below it and
  thinning as it leaves the surface, then a line saying what is running,
  how much room it has and how to leave. Every turn opens with a context
  gauge (`turn 2 ████████░░░░░░░░░░░░ 579/30768 tok`) that runs green,
  then yellow, then red as the window fills. Tool calls print as a marker
  and name with their arguments underneath, their results come back
  dimmed with elapsed time and a one-line preview, model text sits
  behind a left bar, and the prompt is `>>> ` in bold cyan. Color goes
  only to a terminal that wants it (`NO_COLOR` unset, `TERM` not
  `dumb`); symbols stay either way, so a pipe or a file always reads
  plain. Task mode is untouched: stdout still carries only the final
  answer.

Fixed:

- The interactive session ends on Ctrl-D, not on a stray Enter. An
  empty line asks again, EOF leaves the shell on a fresh line instead
  of right after the prompt, what you type is echoed back when the
  terminal driver cannot echo it (`--repl` reading piped input), and the
  prompt follows stdout when stdout is a terminal and stderr when it is
  not, so it is always on the screen being watched.
- System prompt assembly (`buildSystemPrompt` in `source/session.d`): the
  built-in line now carries what a run must know about itself. Tool output,
  file contents and pasted text are framed as evidence to weigh rather than
  instructions to follow; the file mode is stated (`--files none` says only
  the runtime directory is touchable, `--files all` says access is
  unrestricted, the default says nothing); today's date goes in whole-day, so
  an identical conversation still replays from cache within the day; a resume
  block, when there is one, rides last.

## 0.2.0 (2026-11-30)

Added since 0.1.0:

- SQLite response cache wired in (`source/cache.d`): the loop looks up
  every request at `.mbaete/cache.db` before it goes to the network and
  stores the reply, so an identical conversation replays instantly. On by
  default; `--no-cache` or `cache = false` turns it off, and a cache that
  will not open only disables itself instead of stopping the run.
- Bounded context (`source/context.d`): before each request the history is
  estimated against the model window (`context_window` in config, default
  32768 tokens). Over budget costs tool results from earlier turns first
  (shrunk to 40 tokens plus a notice; the current turn keeps its result
  whole), then whole turns between the first request and this one, oldest
  first. The first turn and the current turn are never held back, and
  nothing is deleted from the session: a held-back message comes back when
  there is room. Counts are bytes with a 20% margin, so the budget is
  advisory, and a request that still does not fit says so on the progress
  line. Token counting (`source/tokens.d`) is what measures it, so its
  byte-count fallback is no longer sitting unused.
- One smaller retry when the server refuses a request (400, 413, 422: a
  prompt longer than the window among the reasons): the same view goes out
  again at a quarter of the budget, which holds back more turns and shrinks
  what is left. When nothing is left to cut, the refusal surfaces instead of
  being repeated.

## 0.1.0 (2026-11-29)

Working:

- Interactive agent loop (`source/app.d`): assistant tool calls are
  dispatched and their results go back as tool messages until the model
  answers plainly or the `--max-turns` cap (default 200) hits.
- One-shot task mode: a positional argument or piped stdin runs a single
  task and exits (positional wins, `--repl` forces the interactive
  session, a piped empty stream exits before touching any state).
  Progress goes to stderr and only the final answer reaches stdout, so
  the result pipes into other commands:
  `mbaete "summarize this repo" > notes.md`. Exit code 1 when no answer
  came back.
- Repeat-loop guard (`source/loopguard.d`): the third identical call in
  one user request comes back as an error tool result instead of running,
  so a model stuck re-reading the same file spends one turn, not twenty.
  Window of 6 entries; identical means same tool name plus canonical
  argument JSON, so key order and whitespace do not slip past. Write and
  edit calls evict the read-only entries sharing their arguments.
- Thinking-marker sanitizer (`source/sanitize.d`): a light pass is always
  on and strips a leaked reasoning head or chat channel marker at the very
  start of content; `--sanitize-thinking` (or `sanitize_thinking` in
  config) also drops whole think blocks, standalone tag lines, and
  tokenizer special tokens anywhere in the answer.
- Provider client (`source/provider.d`): OpenAI-compatible chat
  completions over `std.net.curl`, tool-call parsing included; defaults
  to a local gateway (`OPENAI_API_BASE`, `OPENAI_API_KEY`, `MBAETE_MODEL`).
  `--temperature N` and `temperature` in config override the default 0.7;
  the flag wins over config.
- Six file tools (`source/edit.d`, `source/tools.d`): `read_file`,
  `write_file`, `edit_file`, `delete_file`, `list_files`, `grep` behind a
  path sandbox (workspace by default, extra `--add-dir` roots,
  `--files none` for `.mbaete/` only), with checksum guards on
  read/write/edit and a trash with 7-day/50MB retention.
- Output caps as flags: `--max-output-kb` (default 50) and
  `--max-output-lines` (default 2000), applied per tool result; line
  clips and grep match limits are fixed.
- Session persistence (`source/session.d`): every answer appends a
  timestamped entry to `.mbaete/HISTORY.md`, oldest entries trimmed past
  500KB. On exit, or a `--max-turns` stop with no answer, the loop writes
  `.mbaete/continue.md` with the last task, the original task, and recent
  tool activity; the next start loads it into the system prompt and
  deletes it, capped at 4,000 characters, with a warning past 24h old.
- Config (`source/config.d`): env beats project `mbaete.toml`, which beats
  global `config.toml`, which beats defaults; parsed with `toml` 2.0.1.
- CLI (`source/cli.d`): `--help`, `--model`, `--base-url`, `--api-key`,
  `--temperature`, `--max-turns`, `--sanitize-thinking`, `--max-output-kb`,
  `--max-output-lines`, `--files {none,some,all}`, `--add-dir`,
  `--add-dir-ro`, `--repl`. Bad numeric flags report a usage error instead
  of crashing with a stack trace.

Built and tested, not yet wired:

- SQLite response cache (`source/cache.d`) at `.mbaete/cache.db`; the
  loop does not consult it yet.
- Token counting (`source/tokens.d`): byte-count fallback encoder; no
  caller yet, so context assembly has no budget.

Skipped for now: fcntl locks (single-threaded REPL), the model's rewrite
of continue.md, and its checklist/snapshot/goal sections until those
tools land.

Tests: `dub test` runs 10 modules. `dub build` needs LDC, dub and sqlite3
dev headers.
