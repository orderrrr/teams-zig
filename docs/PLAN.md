# Plan

## M1: read-only Teams client

Goal: `teams-zig whoami`, `teams-zig chats` and `teams-zig messages <conversation-id>` work against a real org account, using a skype token and region that `scripts/teams-token.fish` put in the login keychain.

Protocol facts come from `inspo/teams-api/docs/findings.md`.

### Layout

- `src/macos/`: hand-written Security and CoreFoundation bindings, plus a keychain wrapper. The seed of a Zig-friendly macOS API; it holds only what M1 uses.
- `src/chat/`: the Chat Service client and its response types.
- `src/root.zig`: re-exports. `src/main.zig`: the CLI.
- `scripts/teams-token.fish`: sign-in and token capture. Not part of the Zig build.

### Keychain contract

The script and the client share one keychain service name, `teams-zig`, with two accounts:

- `skype-token`: the skype token the web client posts to `/v1/skypetokenauth`.
- `region`: `amer`, `emea` or `apac`.

### Chunks

1. **M1.1 package skeleton.** `build.zig`, `build.zig.zon` with no dependencies, `src/root.zig`, `src/main.zig` printing usage, and a passing `zig build test`.
2. **M1.2 CoreFoundation bindings.** `extern` declarations for the CFString, CFData, CFDictionary and CFRelease calls the keychain needs, and the framework links in `build.zig`. A test round-trips a CFData (nothing reads CFStrings back).
3. **M1.3 Security bindings.** `extern` declarations for `SecItemCopyMatching`, `SecItemAdd`, `SecItemUpdate`, `SecItemDelete` and the `kSec*` constants they use.
4. **M1.4 keychain wrapper.** `KeychainItem.read(gpa)` and `KeychainItem.write(value)` over the bindings, where a `KeychainItem` names the service and account, with OSStatus mapped to a Zig error set. Tests use a throwaway service name and fake values, and delete what they write. The rebuild prompt question is settled in M1.7.
5. **M1.5 token script: sign-in and token.** agent-browser opens Teams for interactive sign-in, then reads the skype token from the startup POST to `/v1/skypetokenauth` (form body), falling back to the `x-skypetoken` header, which only some loads send. Live probes found no `skypetoken_asm` cookie. *Needs your sign-off: new outside tool, and it runs a live sign-in.*
6. **M1.6 token script: region.** Detect the region from the page's `chatsvc/{region}` or `{region}.ng.msg.teams.microsoft.com` requests. If agent-browser can't see network requests, park it and fall back to asking for the region once.
7. **M1.7 token script: keychain write.** Store both values with `security add-generic-password -U -A` under the contract above. `-A` opens the access list, but it does not stop prompts: macOS also keeps a partition list per item, which trusts Apple tools plus each build you click "Always Allow" for, and every rebuild has a new hash. Settled after the gate: the client reads the items through `/usr/bin/security`, which they already trust, so no build is prompted. `KeychainItem` stays as part of the macOS API.
8. **M1.8 Chat Service request.** Build the base URL from the region, and send GET requests with the `Authentication: skypetoken=…` header using `std.http.Client`. Map 401 to a distinct "token expired, rerun the script" error. Redirects are refused so the token never leaves the Chat Service host (Zig 0.17 std never sends `privileged_headers`, so they can't carry it).
9. **M1.9 whoami.** `GET /users/ME/properties`, then parse the `userDetails` JSON string for `name` and `upn`.
10. **M1.10 list chats.** `GET /users/ME/conversations?view=mychats&pageSize=n`. Parse `id`, `threadProperties.threadType`, `threadProperties.topic` and `properties.lastimreceivedtime`, and filter out system streams.
11. **M1.11 read messages.** `GET /users/ME/conversations/{id}/messages?pageSize=n&view=superchat`, then follow `_metadata.backwardLink`. Parse id, type, sender, display name, content and times, and mark deleted messages (`properties.deletetime`).
12. **M1.12 CLI wiring.** `whoami`, `chats` and `messages` commands that read the keychain and print plain text.
13. **M1.13 live check.** Run all three commands against your account, which is read-only. Then run the milestone gate.

### Out of M1

Sending, editing, deleting and reactions (M2). Naming the other person in 1:1 chats, which `chats` shows as `(no topic)` (M2: `/threads/{id}/members` sometimes omits names for 1:1 chats, and the profile API needs a Bearer token). Search, profiles, files and transcripts, which need Bearer tokens (later). HTML-to-text rendering beyond stripping tags.

## M1 gate

**Round 1** (mr-review, STYLE.md and Tiger Style reviews of `0768eea..7a779c7`):
- Message paging asserted on server-controlled page counts; now capped at `page_count_max` and tested with canned pages (`51f36ed`, `64ce135`).
- The skype token could follow a cross-domain redirect. Redirects are refused; Zig 0.17 std never sends `privileged_headers`, so they couldn't carry the token (`51f36ed`).
- Failed requests gave a bare error and stack trace; `main` now prints a hint per known error, with `NotFound` for 404 (`51f36ed`).
- The token script spun for 5 minutes when agent-browser failed; it now exits at once (`5316e10`).
- Duplicate list types merged into `Owned(T)`, one shared `ParseError` (`51f36ed`).
- Style fixes: asserts on outside input moved to boundaries, optionals for absent strings, allocator naming, line length, explicit options, response-size cap, names (`6f913f0`, `51f36ed`).
- Decided: camelCase functions (STYLE 1.6, `21d3d82`); 1:1 chat names for M2; versioning per milestone (`c02f135`).

**Round 2** (reviews of the round-1 fixes):
- `writeText` crashed on an unterminated `<` through a deferred progress assert; fixed and tested (`e4187a8`).
- Style fixes: CoreFoundation and keychain operations as methods, `Dictionary.Entries`, more asserts, remaining explicit options, invalid-data tests (`449ef41`).
- Decided: JSON-mirror fields keep their key names (STYLE 1.6 carve-out); gate records live here.

**Round 3** (reviews of the round-2 fixes):
- `writeText` could still trip its deferred progress assert when a write failed, so `messages | head -1` panicked; fixed and tested (`a3f45ca`).
- Style fixes: `KeychainItem.zig` as a flat type file, `Command.parse`/`run`, preallocated message list, more invariant asserts, explicit build options, invalid-input tests (`8914fe7`).
- Decided: `extern` declarations keep C symbol names (STYLE 1.6); assertion density is met with real invariants, never padding (STYLE 4.5).

**Round 4:** padding asserts removed under the amended STYLE 4.5, borrowed fields documented, NULL `CFDataGetBytePtr` handled for empty items, `ssl_key_log` explicit (`6af8720`, `e62afa7`).

**Round 5:** a dropped connection was reported as an oversized response; fixed and named `SendFailed` (`a2e96ce`, `6cf6c2a`). `Client.chats` renamed `conversations` in code; the CLI command stays `chats` (`dd267d4`).

**Round 6:** std's `fetch` crashes when a connection drops mid-body, so `getUrl` reads the body itself; terminal escapes in server text are shown as `\xNN`; every error gets a hint through an exhaustive switch (`7dbf12c`, `6891574`). Test mode added at the owner's request (`bec78b3`); zero writes to Teams made a standing rule (`b2112c4`).

**Round 7:** short bodies, truncated chunks and compressed-body paths fixed by asking for identity encoding (with a workaround for std writing a broken `accept-encoding` header); UTF-8 C1 controls shown; tokens with CR/LF rejected (`0e79d77`, `c1941df`, `50bded4`).

**Round 8:** a C1 control could be rebuilt across a dropped HTML tag; exhaustive end-of-body check (`5ea4621`).

**Round 9:** server links could inject into the HTTP request line; refused. Token copies zeroed (`8044adb`).

**Rounds 10–13:** missing-region hint, a 60-second watchdog for held connections that starts after `connect` and stands down once the service answers, region hint fit for both modes, small placement fixes (`d58164a` … `2b4b8fa`). The connect "stalls" turned out to be Little Snitch holding each new build (`da20ffa`).

**Round 14:** `std.Uri.parse` can't fail after the link checks, so its catch is unreachable; `checkLink` extracted (`806542c`).

**Round 15:** all three reviews found nothing new. Gate passed.

Decided along the way: STYLE 1.6 (camelCase, JSON and extern name exceptions), STYLE 4.5 (assertion density from real invariants only).

**After the gate (owner decision):** normal runs read the keychain through `/usr/bin/security`, so rebuilds no longer prompt (`33a700c`). **Round 16** named `security`'s exit status, reused `KeychainReadError`, and corrected the watchdog comment and the locked-keychain hint (`730a860`). **Round 17:** no clear violations from any review. M1 resolved.

Carried to M2 as optional polish: say why `security`'s "not found" exit status is 44 (the low byte of errSecItemNotFound); "no access prompt" wording next to the unlock-dialog comment; reflow the watchdog comment; drop or use `security.Status.duplicate_item`, which nothing references.

## M2: read-only improvements

Goal: `chats` names the other person in 1:1 chats, `chats` and `messages` can go back further than the newest 50, and M1's carried polish is done. Everything stays read-only: the zero-writes rule in CLAUDE.md still holds, and every request is a GET.

### Chunks

1. **M2.1 M1 polish.** Why `security`'s "not found" exit status is 44; "no access prompt" wording; reflow the watchdog comment; drop `security.Status.duplicate_item`.
2. **M2.2 who am I, as an MRI.** Find the signed-in user's MRI (`8:orgid:<uuid>`) from a read we already make, most likely `skypeName` in `/users/ME/properties`; check its shape live (keys and format only) before relying on it.
3. **M2.3 last sender per conversation.** Parse the `lastMessage` sender MRI and display name that `/users/ME/conversations` already returns, at no extra request.
4. **M2.4 members (dropped).** A live check showed `/threads/{id}/members` gives no display names in 1:1 chats (`userDisplayName` is null), so it can't name anyone.
5. **M2.5 1:1 names in `chats`.** For a 1:1 chat, show the other person: the last sender's name when that isn't you (free), otherwise the newest sender who isn't you among that chat's 20 most recent messages (one GET). Live: all 41 chats named in 13 s. Names still go through `writeVisible`.
6. **M2.6 counts.** `teams-zig chats [count]` and `teams-zig messages <id> [count]`: optional, bounded counts (conversations follow `backwardLink` pages the way messages already do). Defaults stay 50.
7. **M2.7 live check and gate.** Read-only checks in normal and test mode, then the milestone gate.

### Out of M2

Anything that writes to Teams. Search (needs a second token). Profiles and files.

## M2 gate

**Round 1** (mr-review, STYLE.md and Tiger Style reviews of `fb6fc3f..799795d`):
- The recent-message scan could name a bot or a system event's sender as the other person; only user-written messages count now, in the pure, tested `otherWriterName` (`ec6343b`).
- A long chat list could outrun the 60-second watchdog; at most 40 name lookups per run, chats past that show `(no topic)` (`9ae2e2c`, CHANGELOG `679e9bc`).
- One unreadable chat failed the whole list; a lookup that gets 404, another unexpected status or unexpected JSON now leaves that chat unnamed (`9ae2e2c`).
- Style fixes: one owner for looked-up names, optionals instead of `''`, comptime asserts tying the counts to their types and the watchdog, edge tests for counts (`ec6343b`, `9ae2e2c`).

**Round 2** (reviews of the round-1 fixes):
- A lookup could follow several pages, so 40 lookups weren't 40 requests; lookups now read exactly one page through `Client.recentMessages` (`cd1cfe3`).
- 429 and 5xx during a lookup stop the command instead of leaving every later chat unnamed (`cd1cfe3`).
- A conversation's last sender counts only when the last message is user-written, the same rule as the scan (`cd1cfe3`).
- Style fixes: the lookup budget lives in the caller's loop, `nameSource` is a pure tested decision, more invariant asserts and null-name tests (`cd1cfe3`).

**Round 3:** the skip-or-stop rule became the pure, tested `lookupErrorSkips`; `LastMessage.messagetype` optional; page constants and parameters follow `_limit` for a fixed ceiling, `_max` for a per-call cap (`4251f61`).

**Round 4:** a test for a last message with a null or missing message type (`b7aad5e`); `page_item_count_limit` follows the same naming (`df6a31a`).

**Round 5:** `main.zig`'s fixed count ceilings renamed to `_limit` too; byte sizes and durations keep `_max` (`dbcb506`).

**Round 6:** all three reviews found nothing new. Gate passed. M2 resolved.

Live after each round (read-only, counts only): 41 of 41 1:1 chats named in 11–14 s; `chats 100` lists 94 in about 17 s; `messages 200` returns 200; `chats 0` prints usage.

## M3: watch for new messages

Goal: `teams-zig messages` takes a chat's name as well as its id, `teams-zig watch` prints new messages from all your chats as they arrive, and `chats` marks chats with unread messages. Still read-only: every request is a GET, so nothing registers an endpoint, opens a subscription or marks anything as read. The zero-writes rule in CLAUDE.md still holds.

Added at the owner's request before watch: choose a chat by its exact name.

### Chunks

0. **M3.0 `messages <name or id>`.** An argument that starts with digits and a colon (`19:…`, `48:notes`) is an id, as today. Anything else is a chat name, matched exactly but ignoring ASCII case, against the names `chats` shows: the topic, or the other person in a 1:1 chat. It searches your 100 newest chats, using the free names first and making M2's per-chat lookups only if none of those match, so a match on a free name costs one GET and a miss can take as long as `chats 100`. One match reads that chat; none says so; two or more list them with their ids and exit without reading messages. Pure matching with tests; `chats` keeps printing ids.
1. **M3.1 unread state, checked live.** See whether `/users/ME/conversations` carries a read marker (most likely `properties.consumptionhorizon`, holding the last-read message id and time) and its shape: keys and format only, never content. If it isn't there, unread marks are dropped from M3 and noted here.
2. **M3.2 unread in `chats`.** Parse the read marker and compare it with the last message's time; `chats` shows a `*` on chats with unread messages. Pure comparison with tests.
3. **M3.3 a watchdog per request.** Today the watchdog ends the whole command after 60 seconds, which a long-running `watch` can't live with. It becomes a per-request deadline: each request that gets no answer within 60 seconds still stops the command with the network hint.
4. **M3.4 change detection.** A pure function that compares two conversation lists and returns the chats whose last message time moved forward. Tests with canned lists: new chat, unchanged, moved, older.
5. **M3.5 `teams-zig watch`.** Every 10 seconds, list the 50 newest conversations (one GET). For each chat that changed, read its newest page (one GET) and print the messages newer than the last one seen, with the chat's name, through `writeVisible`. Ctrl-C ends it. The first poll only records where things stand; it prints nothing old.
6. **M3.6 limits.** At most 10 chats read per poll so a burst can't flood the service; a 429 or 5xx backs off (doubling, up to 5 minutes) instead of stopping; an expired token stops with the token-script hint.
7. **M3.7 live check, 0.3.0 and gate.** Read-only live check (counts only), CHANGELOG, then the milestone gate.

### Out of M3

Sending or any other write. Push notifications through an endpoint subscription (registering one is a write). Search. Desktop notifications.

## M4: readable messages (decided, not yet planned)

Decided by the owner on 2026-11-06, after `messages 48:notes` printed `\x0d` and lost its line breaks. The detailed chunk plan comes after M3 and needs approval.

- `RichText/Html` content renders as Markdown instead of having its tags stripped. `<b>`/`<strong>` → `**`, `<i>`/`<em>` → `_`, `<s>` → `~~`, `<code>` → `` ` ``, `<pre>`/code blocks → fenced blocks, `<a href>` → `[text](url)`, lists → `- `/`1. `, `<blockquote>` → `> `, `<p>`/`<br>`/`<div>` → line breaks. The HTML's own whitespace collapses and `\r` is dropped. Underline becomes plain text and emoji images use their alt text.
- Layout: a header line per message (time and sender), then the body, then a blank line between messages. Bodies aren't indented, since an indent means a code block in Markdown.
- Changed by the owner on 2026-11-06 after seeing it: the compact layout stays. Each message starts on its `time  sender: ` line, a multi-line body continues on the lines below, and there's no blank line between messages.
- Literal `*` and `_` in typed text aren't escaped at first.
- M3 stays as approved: `watch` prints through today's `writeText` until M4.
- No JSON or HTML output; Markdown is the format.

### What the messages hold

Measured live over the newest 50 messages of 30 chats (tag and attribute names and counts only): `p` 1872, `br` 773, `span` 439 (mostly `@`mentions), `strong` 149, `blockquote` 130 (125 are quoted replies), `img` 110 (81 pasted images, 28 emoji), `a` 106, `li` 21, `code` 17, `pre` 12, `div` 11, `ul` 5, `ol` 2, `h2`/`h3` 1 each. About 1100 lines of HTML content hold a `\r`.

### Chunks

Planned 2026-11-06 under the owner's instruction to plan, review and complete M4, and revised after a plan review. Plan decisions beyond the owner's list: `s`/`strike`/`del` → `~~`, `h1`–`h3` → `#`, images other than emoji → `[image]`.

Safety holds throughout: every byte from the message (text, `href`, `alt`, `<pre>` content) goes through `writeVisible`; only the writer's own markers (`**`, `` ` ``, `> `, `- `, fences) are written raw. Wherever a byte is dropped or collapsed (`\r`, HTML whitespace), the text is split there and each piece is written separately, never joined in a buffer, so a C1 control can't form across the gap. Numeric entities (`&#27;`) are not decoded.

1. **M4.1 HTML reader.** A pure iterator over a message's HTML yielding text runs, entities and tags (name, opening or closing, and an attribute lookup for `href`, `alt` and `itemtype`). The first `>` ends a tag, as today (Teams writes `>` in values as `&gt;`). `writeText` switches to it with unchanged output; it keeps its guarantees (always moves forward, an unterminated tag is dropped, unknown entities pass through). Tests, including `<a href="x>y">` degrading harmlessly.
2. **M4.2 Markdown writer: lines and whitespace.** A writer that collapses the HTML's own whitespace, trims it at every line start (so no line becomes an indented code block), drops `\r`, turns `p`, `div` and `br` into line breaks, writes at most one blank line in a row, and trims blank lines at both ends. One line-start routine writes every line's prefix (empty for now). Existing `writeText` expectations change here, since line breaks now appear. Tests per rule, plus `\xc2\r\x9b` and `\xc2\n\x9b` staying escaped.
3. **M4.3 inline markup.** `b`/`strong` → `**`, `i`/`em` → `_`, `s`/`strike`/`del` → `~~`, `code` → `` ` ``, `u` → plain, `a href` → `[text](url)`. An opening marker waits for the first non-space text (one pending marker), so empty markup writes nothing and edge spaces sit outside the markers. Mentions stay plain text. A test with `\x1b` in an `href`.
4. **M4.4 quotes.** `blockquote` → `> ` per level at every line start, depth bounded at 8 (deeper shown at 8). Tests include a reply quote in Teams' shape (`itemtype` ending `/Reply`, a `strong` sender, a `p` preview; fake values).
5. **M4.5 lists.** `ul`/`ol` → `- ` and `1. `, nested lists indented two spaces per level, a stack bounded at 8 (deeper shown at 8); `br` inside `li` continues the item. Tests include a list inside a quote.
6. **M4.6 code blocks.** `pre` → a fenced block, whitespace kept and `\r` still dropped, every line still prefixed (quotes stay quoted). Tests include `pre` inside a quote and `\xc2\r\x9b` inside `pre`.
7. **M4.7 headings and images.** `h1`–`h3` → `#`, `##`, `###`. An `img` whose `itemtype` ends `/Emoji` → its `alt` text; any other `img` → `[image]`. Tests with `\x1b` in `alt`.
8. **M4.8 layout.** `messages` and `watch` print a header line per message (`time  sender`, through `writeVisible`, sender falling back to the MRI, then "(unknown sender)"; `watch` adds `[chat] ` first), then the body, then a blank line after every message, the last included. Plain `Text` messages drop `\r` (split, as above) and get the same layout; `(deleted)` and `[type]` bodies sit under their header the same way.
9. **M4.9 live check, 0.4.0 and gate.** Read-only live check, counts only: no `\x0d`, no leftover tags (`<` followed by one of the measured tag names and `>` or a space), escaped control bytes counted, emoji alt outputs about equal to emoji images, headers equal to messages. CHANGELOG with the new `messages` and `watch` layout under "Changed", then the milestone gate.

### Out of M4

Sending or any other write. Escaping, so body lines starting with `#`, `>`, `- ` or `1. ` read as Markdown, and `` ``` `` inside a code block ends it early. Leading spaces in plain `Text` messages are kept. Colours. JSON or HTML output. Short local times, an `unread` command and `help` (candidates for later).

## M3 gate

**Round 1** (mr-review, STYLE.md and Tiger Style reviews of `2818892..20fc333`):
- A chat named with a leading time, like "9:30 Standup", was taken for an id and got a 404; ids never hold whitespace, so anything with a space is a name (`d3d85b9`).
- `Seen` grew without bound over a long `watch`; it now has a fixed `chat_count_limit` (1024). Decided: when full, its marks fold into `mark_first`, so nothing shown comes back, at the cost of skipping an older unshown message in an unread chat after 1000+ distinct chats. Its tests caught two regressions on the way: a new chat could start below `mark_first`, and first-poll chats were raised to it (`0471cb9`).
- Style fixes: fixed-size first-pass names, `errdefer` in `Seen.record`, `printNewMessages` asserts `seen.changed`, comptime asserts tying the backoff to the poll and a poll's reads to the watchdog; a comment that `watch` reads one page per changed chat (`48e4590`, `0471cb9`, `d3d85b9`).

**Round 2:**
- `findChat` asserted the service sent at most 100 chats, which the service decides; `Client.conversations` now keeps at most what it asked for (`8bd2326`).
- `Seen` allocates nothing after `init`: ids are copied into storage reserved up front, and an over-long id is `ConversationIdTooLong` with a hint (`8bd2326`).
- `mark_first`'s doc, a nested condition, a comptime assert tying `watch`'s poll to `Seen`, `known_names_buffer` (`4ef3201`, `8bd2326`).

**Round 3:** `Seen`'s starting values at declaration (STYLE 3.6), a `u32` byte counter with its bound asserted, `fold`'s precondition asserted (`452ee01`).

**Round 4:** a post-clear assert in `fold` removed as padding (STYLE 4.5 over Tiger) (`7d10199`).

**Round 5:** all three reviews found nothing new. Gate passed. M3 resolved.

Live after the rounds (read-only, counts only): `watch` printed real incoming messages; `chats 100` lists 94; chats open by exact name, upper-cased names match, and a missing name ends with the hint.

Not done in M3: the self-chat row in `chats` stays as `notes (no topic) 48:notes`; the owner chose to keep it.


## M4 gate

**Round 1** (mr-review, STYLE.md and Tiger Style reviews of `d6f219f..ee877dc`):
- An empty heading put `## ` on the next paragraph, and an empty item in a nested list gave the outer item's next line a stray `- `; both fixed and tested (`169ac60`).
- Owner request during the gate: the compact layout stays (`time  sender: ` then the body, continuing below), not a header line, body and blank line (`7bd0ae3`).
- STYLE fixes: an optional heading level, no trivial `Reader.init`, one optional code-block state, one record of open marks, no flag picking two prefix paths (`a59e49f`).
- Tiger fixes: compound conditions split, sized integers, no aliases, positive flags, asserts on values the writer controls (`5872606`).

**Round 2:** `tag` dispatches once to open and close handlers, so no handler takes a flag picking between two paths (STYLE 5.5); spacing uses early returns (STYLE 5.4); no alias to the code-block state, and a written mark is asserted to be open (`abf2df2`).

**Round 3:** helpers split from one caller carry its name (`ac2312e`).

**Round 4:** the same naming applied to every single-caller helper in `markdown.zig`; two one-caller helpers folded into their callers (`fef24e0`).

**Round 5:** mr-review and STYLE.md found nothing. Tiger raised whether the call-history naming rule reaches a type's own methods (`Output.text`, `entity`, `tag`, `finish`, called only by `writeHtml`; `List.markerWidth`). Parked for the owner: the literal reading renames the type's whole interface.

Owner decision: the call-history prefix is for helpers split out of a function; a type's methods driven from outside are its interface (STYLE 1.6, `a6702e6`).

**Round 6:** all three reviews found nothing new under the amended rule. Gate passed. M4 resolved.

Live after each round (read-only, counts only): about 505 messages across 11 chats (48:notes and the 10 newest) render with no `\x0d`, no raw control bytes and no leftover tags; code fences pair up.

Decided along the way: compound conditions, aliases and flag parameters are refactored away rather than waived; the incremental compiler was tried at the owner's request and isn't usable on arm64 macOS with Zig 0.17 (it crashes, and the self-hosted backend emits a binary that won't run), so builds stay as they are (about 3.3 s per rebuild).

## Polish: times, unread, escaping (0.5.0)

Asked for by the owner on 2026-11-06 as a polish pass with a review before M5 (sending). It stays read-only. Plan decisions:

- Times are shown in local time, with the time zone taken from CoreFoundation's system time zone and the offset found for each moment, so daylight saving is handled. A time from the same local day shows as `14:05`, one from the previous six days as `Mon 14:05`, and anything older as `2026-10-12 14:05`. A timestamp that doesn't parse is shown as it came.
- `unread` reads your 50 newest chats. For each unread one (the same test as the `*` in `chats`), up to 10 chats, it reads that chat's 20 newest messages and prints the text messages newer than your read marker, in `watch`'s `[chat] time  sender: body` form. More than 10 unread chats ends with a line saying how many weren't shown, and none prints `No unread messages.` It never marks anything as read.
- In HTML messages, typed text at the start of a line that would read as a Markdown block gets a `\` in front: `#`, `>`, `-`, `*` or `+` followed by a space, digits followed by `.` or `)` and a space, and `` ``` ``. Inline `*` and `_` stay as typed. Code block contents and plain `Text` messages are unchanged.

### Chunks

1. **P.1 time zone.** CoreFoundation's offset from GMT at a given moment, in `macos.core_foundation`.
2. **P.2 short times.** Parsing the service's ISO timestamps and writing them in the short local form. Tests with fixed times and offsets.
3. **P.3 times in output.** `chats`, `messages` and `watch` use the short form, and `chats` pads the column to its widest form.
4. **P.4 unread.** The `unread` command, sharing `watch`'s message printing.
5. **P.5 escaping.** Line-start escaping in the Markdown writer.
6. **P.6 0.5.0 and gate.** A read-only live check (counts only), CHANGELOG, the version, and the three reviews, recorded below.

### Out of the polish pass

Anything that writes to Teams. `` ``` `` inside a code block still ends it early. Colours. `help`, which the usage text already covers.

## Polish gate

All six chunks done; live check (read-only, counts only) over 11 chats: every header in a short form, no ISO timestamps left, no `\x0d`, no leftover tags, fences paired; 28 typed line starts escaped (16 `* ` bullets, 12 numbered lines); `unread` agreed with the `*` count in `chats`.

- **Round 1.** mr-review: the changelog claimed escaping for every message (plain `Text` and inline `*`/`_` aren't; now listed as known limits); `printMessagesAfter` had no test (added). STYLE 1.6: `parseIso`'s helpers carry its name. Tiger Style: `Command.run` went past 70 lines (the chats arm moved out), options structs for `short_time.write` (`Times`) and the date maths (`Date`), units last (`now_seconds`), compound conditions split, `@divFloor`/`@mod` and `s_per_min`, `textEscapeIndex` returns `?u32` with CommonMark's 9-digit cap, added asserts (whole-second zone offsets, date ranges, `unread`'s counts), an alias removed.
- **Round 2.** mr-review: a test for the 9-digit cap, another alias, unsigned time parts. STYLE 5.4 over Tiger's else-if rule: the day prefix moved to `writeDay` with guard clauses, which satisfies both. Tiger Style: compound conditions in the escaping, qualifiers last (`at_day`), `parseIso` asserts its result, helpers split from `run` carry its name (`runChats`, `runUnread`), test constants in seconds.
- **Round 3.** mr-review: `writeDay`'s comment read as "yesterday". STYLE 1.6: `writeDay`'s helpers carry its name. Tiger Style: the time is computed after the day is written, close to its use.
- **Round 4:** all three reviews found nothing new. Gate passed. Polish pass resolved at 0.5.0.

## M5: send messages, written in Markdown

Asked for by the owner on 2026-11-06: sending, with Markdown turned into Teams' format. Testing uses the owner's own account, sends only to their notes chat (`48:notes`), and is kept to a minimum. Plan approved by the owner on 2026-11-07, on the condition that the live send (M5.5) waits for their go-ahead at that moment; until then nothing is sent.

Protocol (from `inspo/`, facts only): `POST /v1/users/ME/conversations/{id}/messages` with JSON `content` (HTML), `messagetype: "RichText/Html"`, `contenttype: "text"`, `clientmessageid` (a fresh number) and `imdisplayname` (your name); the answer carries `OriginalArrivalTime`, the new message's id.

Plan decisions:

- `teams-zig send <chat> <text>`: `<chat>` as for `messages` (an exact name or an id), the text as one argument (quote it). No stdin, no files, no editing or replies.
- A hard-coded allow list holds only `48:notes`. Any other chat, however chosen, fails with `error.SendNotAllowed` before a request is made. Widening it is a later owner decision.
- A send is never retried, since a retry after a lost answer could post twice. Any failure is reported and the command stops.
- Text over 16 KiB is refused before any request (Teams' own limit is near 28 KB of HTML, and escaping grows the text).
- Markdown supported, mirroring what `messages` shows: paragraphs and line breaks, `**bold**`, `_italic_` and `*italic*`, `~~strike~~`, `` `code` ``, `[text](url)` (only `http`/`https` links; others stay as text), `- ` and `1. ` lists (one level), `> ` quotes, `` ``` `` fences and `#`–`###` headings. A `\` before punctuation keeps it literal. All text is HTML-escaped (`&`, `<`, `>`, `"`), so nothing typed becomes markup.
- Tests check that rendering the produced HTML back with `markdown.writeHtml` gives the Markdown typed, for each supported form.
- The zero-writes rule in CLAUDE.md stays as written; the owner's lift covers only sends to `48:notes` during M5.

### Chunks

1. **M5.1 Markdown inline to HTML.** Escaping, bold, italic, strike, code, links, backslash escapes, in a new `src/chat/teams_html.zig`. Round-trip tests.
2. **M5.2 Markdown blocks to HTML.** Paragraphs, line breaks, lists, quotes, fences, headings. Round-trip tests.
3. **M5.3 `Client.send`.** The POST, its JSON body built with `std.json`, no retry, the answer's id parsed. Tests on the body and the answer with fake values; no network.
4. **M5.4 `send` command.** Parsing, the 16 KiB cap, the allow list checked after the chat is resolved and before the request, the new message's time printed. Tests for refused chats and sizes.
5. **M5.5 one live send.** One message to `48:notes` holding each supported form, read back with `messages 48:notes 1` and compared by counts; at most one retry of the check, never of the send.
6. **M5.6 0.6.0 and gate.**

### Out of M5

Sending anywhere but `48:notes`. Editing, deleting, reacting, replies, mentions, files and images. Marking as read. Nested lists.

### M5 live send

On 2026-11-07, with the owner's go-ahead at that moment: one `send` to `48:notes` holding every supported form. Read back with `messages 48:notes 1`, each form came back as typed; the only differences are the blank lines `messages` always puts after lists and around quotes. Nothing was retried. Reads checked live first, after the GET path's refactor in M5.3.

## M5 gate

- **Round 1.** mr-review: the watchdog's timeout hint now says to check the chat after a send, like the other send-failure hints; a link address keeps paired brackets (`Foo_(bar)`); an italic closes only with the byte that opened it. Owner-reported during the gate: `messages` drew the blank line before a quote with the quote's `>`; fixed, and an escaping test that had recorded the wrong output corrected. STYLE: the inline writer became an `Inline` state type with guard-clause helpers (no sentinel `0`, no deep nesting), `Block` a union carrying the code block's line count, one `before` enum for two bools. Tiger Style: `u32` indexes, helper preconditions asserted, a `NewMessage` options struct, explicit JSON write options, the id buffer sized from `maxInt(u64)`, the answer's id range-checked, the HTML capped at 28 KiB before sending, `@divFloor`, `send_chat_ids_allowed`, GET or POST decided once.
- **Round 2.** mr-review: `writeInline`'s progress assert sat in a `defer`, so a failed write would have panicked; the changelog gained the quote fix. STYLE: `breaks_pending` became a union whose blank case carries its quote depth; the marker-open helpers became `Inline` methods. Tiger Style: an upper bound on the answer's id, `*const` for `NewMessage` and `Payload`, types and limits at the top of `Client.zig`. `post` went back to its plain name, since STYLE 1.6 makes a type's methods its interface (round 1's `sendPost` reverted).
- **Round 3.** mr-review: the id bound needed a day's margin for time zones. Tiger Style: one bound for shown times, `short_time.gmt_seconds_max`, which `parseIso` enforces (a `9999-12-31` timestamp could previously overflow the display), `shortTimeAt` asserts, and a comptime assert ties to `message_id_max`.
- **Round 4.** Tiger Style: `parseIso`'s tests now sit on both sides of the bound.
- **Round 5:** all three reviews found nothing new. Gate passed. M5 resolved at 0.6.0.

Reads were checked live after each change to the request code (counts only). The only write in M5 was the one approved send to `48:notes`.

## After M5: send to any chat (0.7.0)

On 2026-11-07 the owner asked to remove the notes-only restriction. `send` now writes to any chat chosen by exact name or id; the allow list, `SendNotAllowed` and their tests are gone, and the size checks stay before any request. No live send was made for this change; live sends stay limited to `48:notes`, with the owner's go-ahead each time.

## 0.7.1 and 0.8.0: code spans and fences (owner-reported)

The owner sent a snippet wrapped in ``` on one line (fish had joined the lines) and it was cut at the first inner backtick. 0.7.1 matched code spans by backtick run length, as CommonMark does. The owner then chose Teams' compose-box behaviour over CommonMark for three or more backticks: 0.8.0 makes ``` a code block wherever it is typed, with surrounding text as its own paragraphs. One live send to `48:notes` (owner-approved at the time) came back with every form as intended.

## 0.8.1: `messages` shows code holding backticks (open item)

`messages` wrapped inline code in one backtick, so code holding a backtick read ambiguously. It now fences code with one more backtick than the longest run inside it (found by looking ahead in the raw HTML to `</code>`), capped at 16, with a space inside each end when the fence is longer than one. No live calls; the change only affects reading.

- **Round 1.** mr-review: the CHANGELOG's own example was ambiguous; a comment says why a long run at a line's start isn't a fence. STYLE: `code_ticks`' bounds asserted where used (4.5). Tiger Style: the link assert as an implication, `writeMarker` switching on `side`, sized counters capped as they count, paired bounds asserts and a comptime check that the cap fits `u8`, tests for the cap, an unclosed `<code>` and `</CODE>`.
- **Round 2.** mr-review: nothing new. STYLE: a `ticks >= 1` assert that a `u8` plus one always meets was padding (4.5), so it went. Tiger Style: an exhaustive switch instead of `else`, a comptime lower bound (`code_ticks_max >= 2`), the counters named in ticks rather than `len`.
- **Round 3:** all three reviews found nothing new in the code. Gate passed.

Also in this pass: CLAUDE.md's zero-writes section now says `send` may write, and agents' live sends stay on `48:notes` with the owner's go-ahead each time.

## M6: MCP server

Asked for by the owner on 2026-11-23: an MCP server, so an agent can read Teams and send through teams-zig. Plan approved by the owner on 2026-11-23, with the answers below.

Protocol: MCP over stdio. Each message is one line of JSON-RPC 2.0 on stdin or stdout. The server answers `initialize`, `ping`, `tools/list` and `tools/call`, and ignores every notification.

Owner decisions (2026-11-23):

- A new `teams-zig mcp` subcommand speaks MCP. It reuses the CLI's code and uses only `std`, so `build.zig.zon` keeps `.dependencies = .{}`.
- Five tools: `whoami`, `chats`, `messages`, `unread` and `send`. Each takes the CLI command's arguments and returns the text that the CLI command prints. `watch` is not a tool, because it never ends.
- The `send` tool keeps the CLI's checks: the chat is an exact name or an id, the text is at most 16 KiB, and a send is never retried.
- The watchdog stays: a Chat Service stall of more than 60 seconds ends the server.
- Agents call the MCP `send` tool only for a message that the owner requested in that session, and show the owner the chat and the text before each send (M6.10).
- The owner registers the server at user scope and puts `mcp__teams-zig__send` in the `ask` list, which prompts even in `bypassPermissions` mode.

Plan decisions:

- The commands move out of `main.zig` into `src/commands.zig`, so `main.zig` and the server share one copy. No behaviour changes in that move.
- The server is `src/Server.zig`. It reads from an `Io.Reader` and writes to an `Io.Writer`, so tests drive it with fixed buffers and no network.
- Tool arguments are JSON objects with the CLI's names: `chats {count?}`, `messages {chat, count?}`, `send {chat, text}`; `whoami` and `unread` take none. Counts are JSON integers with the CLI's limits (1–100 for `chats`, 1–12800 for `messages`). One parser, shared with `Command.parse`, applies the limits.
- Each tool call reads the token and region again (keychain, or test mode's environment), as each CLI run does. A token that `scripts/teams-token.fish` stores while the server runs then works with no restart.
- A failed command gives a tool result with `isError: true`. Its text is what the command printed before it failed (for example, the ids that `ChatNameAmbiguous` lists) and then the CLI's hint for that error. The hint text moves from `reportError` into one function that both use.
- Bad tool arguments also give `isError: true`, with the tool's usage line, so the agent can correct the call. An unknown tool name or method is a JSON-RPC error (`-32602`, `-32601`), as MCP specifies.
- `initialize` answers with the client's protocol version if it is `2025-06-18` or `2025-11-25`, and with `2025-11-25` otherwise. Both versions have no JSON-RPC batches, and the server uses no feature that differs between them. A JSON array (a batch) gets `-32600`.
- The server announces only the `tools` capability. No resources, prompts, logging, progress or cancellation.
- Tool annotations: the four reads have `readOnlyHint: true`. `send` has `readOnlyHint: false`, `destructiveHint: false`, `idempotentHint: false` and `openWorldHint: true`, so a client can ask before each send.
- Limits: a request line is shorter than 256 KiB (16 KiB of text can grow about six times with JSON escapes). A longer line gets `-32700` and is skipped up to its newline; a line longer than 64 MiB stops the server, since its input is not MCP. Each request is parsed in a fixed 2 MiB of memory, and one that needs more gets `-32603`. A tool's text is at most 1 MiB, written into a fixed buffer; more fails the call with a hint to ask for fewer.
- Calls run one at a time, in the order they arrive. End of stdin ends the server with exit code 0.
- stdout carries only protocol messages. stderr carries only two lines: the watchdog's, and "teams-zig: the MCP server stopped: <error>" when stdin fails or a line passes 64 MiB.
- The watchdog starts once with the server. It counts only time spent waiting on the Chat Service, so time spent waiting for the next request does not count. A stall past 60 seconds ends the server, as it ends the CLI.
- The live checks run the server with a script that pipes JSON lines into `zig-out/bin/teams-zig mcp`. No Claude Code config is changed.
- The version becomes 0.9.0.

### Chunks

1. **M6.1 commands in their own file.** Move `Command`, `Clock`, the `run…` functions and their helpers from `main.zig` to `src/commands.zig`. `main.zig` keeps `main`, `usage` and the watchdog. The existing tests move with the code and pass unchanged.
2. **M6.2 error hints as text.** Split `reportError` into `writeErrorHint(writer, err, status)`, which writes only the hint, and the CLI's line around it. Tests for the hint of each error kind (one per `switch` group), and for the CLI's line staying as it was.
3. **M6.3 shared argument checks.** Move the count and chat checks out of `Command.parse` into functions that the JSON parser can call too. `Command.parse`'s tests pass unchanged.
4. **M6.4 request lines.** `Server` reads one line up to 256 KiB and parses the JSON-RPC envelope: `jsonrpc` is `"2.0"`, `id` is a number, a string or missing (a notification), `method` is a string, `params` is optional. Tests for a good request, a notification, bad JSON (`-32700`), a batch and a missing method (`-32600`), and an overlong line skipped up to its newline.
5. **M6.5 initialize and ping.** The `initialize` answer (protocol version, `tools` capability, `serverInfo` with name `teams-zig` and the version, which `build.zig` reads from `build.zig.zon` and passes in as a build option), `ping`'s empty result, `-32601` for an unknown method, and no answer to a notification. Tests for each, and for both protocol versions and an unknown one.
6. **M6.6 tools/list.** The five tools with their descriptions (from `usage`), input schemas and annotations. A test compares the whole answer with the expected JSON.
7. **M6.7 tools/call arguments.** Turn a tool name and its `arguments` object into a `Command`, with the checks of M6.3. Tests for each tool's good arguments, each limit's edges, a wrong type, an unknown field, a missing field and an empty text (all `isError: true` with the usage line), and an unknown tool (`-32602`).
8. **M6.8 tools/call results.** Run the `Command` with a writer on the 1 MiB buffer, then build the result: the text, or the text and the hint with `isError: true`. The run goes through a function the test can replace, so tests use fake output and fake errors with no network. A test for output over 1 MiB.
9. **M6.9 `mcp` subcommand.** `teams-zig mcp` in `Command.parse` and `usage`. `main` starts the watchdog, then runs `Server` on stdin and stdout until end of stdin. Each call connects as the CLI does and frees the client after the call. A test runs `Server` over a fixed input holding `initialize`, `tools/list` and end of input.
10. **M6.10 CLAUDE.md for the `send` tool.** Change "Writes to Teams" so that the MCP `send` tool may post too, with the same rule for agents' live sends (`48:notes` only, kept minimal, each one confirmed at that moment). Add: "Agents call the MCP `send` tool only for a message that the operator requested in that session. Before each send, agents show the operator the chat and the text." This edit is the only change outside the code.
11. **M6.11 live read check.** Pipe `initialize`, `tools/list`, `whoami`, `chats 5`, `messages 48:notes 1` and `unread` into the built server. Compare each tool's text with the same CLI command's output (the relative times can differ if a minute passes). Counts only in the report; reads only.
12. **M6.12 one live send.** One `tools/call send` to `48:notes`, only after the owner confirms that send at that moment. Read it back with the `messages` tool. Never retried.
13. **M6.13 0.9.0 and gate.** Version, CHANGELOG entry, then the milestone gate.

### Owner step: register the server

After the gate, the owner registers the server in Claude Code; agents do not change Claude Code config. For example: `claude mcp add --scope user teams-zig -- <repo>/zig-out/bin/teams-zig mcp`. Claude Code then names the tools `mcp__teams-zig__whoami` and so on. The owner also puts `mcp__teams-zig__send` in the `ask` list in `~/.claude/settings.json`, so Claude Code asks before each send, even in `bypassPermissions` mode.

### Out of M6

`watch` as a tool, and any server-to-client messages (notifications, progress, logging). Resources and prompts. Cancelling a call. Running calls in parallel. HTTP transport. Any write but `send`.

### M6 live send

On 2026-11-23, with the owner's go-ahead in the work session at that moment: one `tools/call send` through `teams-zig mcp` to `48:notes`, text "M6 MCP send check: **bold**, _italic_, `code`.". The tool answered "Sent 15:51."; the `messages` tool read it back with every form as typed. Nothing was retried. This was the only write in M6.

## M6 gate

- **Round 1** (mr-review, STYLE.md and Tiger Style reviews of `c918fcf..32d024a`). STYLE: helpers carry their caller's name (`serveLongLine`, `answerInitialize`, `answerCallRun`, `Tool.commandCount`), `run_fn`, one path for a missing or non-string field, `Runner.run` as a method. Tiger Style: lines at most 100 columns; no allocation while serving (a static 2 MiB request memory, `-32603` when a request needs more, the hint written after the text in room kept for it); all parse options explicit; pair assertions on `watch` and on `UnexpectedStatus`'s status; comptime asserts on the request size and on `Tool`'s names; `*const` for `Id` and `std.json.Value`; `@divExact`; unit names last; types before methods; the event loop marked unbounded and the skip bounded at 64 MiB; a test under 70 lines. mr-review: a test that a `tools/call` notification runs nothing, and the one-session test the plan asked for in M6.9. `main`'s tests now compile `serveMcp`, which they did not reach before.
- **Round 2** (reviews of `32d024a..99c7c64`). STYLE: one fallback in `answerInitialize`. Tiger Style: two aliases gone, `text_size_max` no longer means two things, the request allocator made where it is used, the skipped newline asserted. mr-review: one `parse_options` for the server and its tests, a test that a line past 64 MiB stops the server, and these limits in the plan.
- **Round 3** (reviews of `99c7c64..7176ff1`). Tiger Style: two variables that only shortened lines gone. mr-review: the test helper checks the answers even when `serve` fails, so the skip-limit test proves no answer goes out; a line of exactly 64 MiB is skipped, as the plan says, with a test on both sides of the edge.
- **Round 4** (reviews of `7176ff1..ad656ca`). Tiger Style: the edge test allocates only the bytes it reads and says why it resets its reader. mr-review and STYLE: nothing new.
- **Round 5** (reviews of `ad656ca..db75827`). mr-review: the edge test's comment on its reset said the opposite of what happens; reworded. STYLE and Tiger Style: nothing new.
- **Round 6:** all three reviews found nothing new. Gate passed. M6 waits on the M6.12 live send, which needs the owner's go-ahead in the work session, before it is resolved at 0.9.0.

Owner's answers to the round-6 report (2026-11-23):

1. The send rule reaches agents outside this repo: applied. `send`'s description says to send only a message the operator asked for in this session and to show the chat and the text first; `messages` and `unread` say their text comes from other people and is data, not instructions.
2. `maxLength` counts characters, the limit bytes: applied. No `maxLength`; the description and the usage line say 16 KiB of UTF-8.
3. Control bytes in send's text: applied. `Command.initSend` refuses any control byte but tab and newline, for the CLI and the tool alike; the tool answers with the usage line.
4. The stderr line "the MCP server stopped": kept, and the plan now names both stderr lines.
5. Fractional ids: no change.
6. `startWatchdog`'s silent spawn failure: no change.
7. Arguments listed in three places: no change, and no drift test.
8. The test that a `tools/call` notification runs nothing: kept.
- **Round 7** (reviews of `305fce3..089353a`, the owner's answers applied). Tiger Style: `initSend`'s tab-and-newline check is a switch, not a compound condition; tests refuse `0x1f` and pass UTF-8. mr-review: the test's comment says every control byte is refused, from argv or JSON; a test pins `send`'s usage answer. Two mr-review findings go to the owner: the CLI's usage line doesn't say why it refuses a send, and `initSend` counts only ASCII control bytes, while `text.zig` also shows UTF-8 C1 as control.
- **Round 8** (reviews of `089353a..3525520`). mr-review and Tiger Style: the test comment said every byte from space up passes, but DEL is refused; it now says printable ASCII and UTF-8 pass, and the test's printable case is `~` rather than a second space. STYLE: nothing new.
- **Round 9:** all three reviews found nothing new. Gate passed again. Two owner questions from round 7 are open (the CLI's usage line for a refused send; C1 control characters in `initSend`), and the M6.12 live send waits for the owner's go-ahead in the work session.

Owner's answers to the round-7 questions (2026-11-23): the CLI's usage line for `send` gives its rules (at most 16 KiB of UTF-8, with no control characters but tab and newline); `Command.initSend` uses `chat.text.controlLenAt`, now pub, so UTF-8 C1 controls are refused too.
- **Round 10** (reviews of `abd2256..5a6072b`, the round-7 answers applied). Tiger Style: a test refuses U+009F, the last C1 control, so both ends of the range are pinned. mr-review and STYLE: nothing new. Deferred, for the owner: nothing checks that argv text is valid UTF-8, so a lone 8-bit C1 byte (`0x9B`) from the CLI passes, as `messages` would show it.
- **Round 11:** all three reviews found nothing new. Gate passed. With the M6.12 live send done, M6 is resolved at 0.9.0, pending the owner's step to register the server.


## M7: faster reads and sends

Asked for by the owner on 2026-11-23, after the speed report: teams-zig is slow because the Chat Service host (`{region}.ng.msg.teams.microsoft.com`) is about 230 ms away, every process and every MCP call opens a new connection (about 0.7 s), requests run one after another (about 0.3 s each, with `whoami` before most commands and name lookups for 1:1 chats), and lists come uncompressed. Plan approved by the owner on 2026-11-23, with these answers: the cache file is `~/Library/Caches/teams-zig/cache.txt`; chat-name entries have no age limit; M7.13 is one live send by name to `48:notes`, confirmed by the owner at that moment in the work session. The front-door check (M7.1) waits for the owner's go-ahead in the work session; M7.2 and M7.3 start only after it succeeds.

Owner decisions (2026-11-23):

- **Front door.** Requests go to `https://teams.microsoft.com/api/chatsvc/{region}/v1`, whose edge is 25–45 ms away. First one authenticated `whoami` GET checks that the skype token works there; the switch happens only if it does. The owner knows the check sends the token to `teams.microsoft.com`.
- **Disk cache** of three kinds of entry: your own user (the `whoami` result), the other person's name in 1:1 chats, and a map from chat name to chat id. `messages <name>` and `send <name>` use the map. The owner knows a stale entry can make `send` post to the wrong chat.
- **MCP keeps one client** and its connection across tool calls, and reads the keychain again only after the token expires. A read call may reconnect once; a send call never retries. (Changed at the gate, Q6: the token and region are read for every call and compared with the kept client's in memory.)
- **gzip.** Requests ask for gzip bodies, decompressed with `std.compress.flate`.

Expected gains (from the speed report):

| Fix | Saves |
|---|---|
| Front door | ~0.5 s on every CLI command and every MCP call (a new connection plus the first request: 0.31–0.37 s, against 0.86–1.04 s) |
| Cache: your user | ~0.3–0.55 s on `chats`, `unread`, `messages <name>` and `send`; ~0.6 s on `send <name>`, which asks twice |
| Cache: chat name to id | the 100-chat list (~0.86 s) and up to 40 lookups (~0.32 s each) on `messages <name>` and `send <name>` |
| Cache: 1:1 names | ~0.32 s per 1:1 chat where you wrote last, on `chats` and on a name that misses the map |
| MCP client kept | ~0.7 s per call after the first (~0.2 s once the front door is in) |
| gzip | ~0.4–0.5 s where the chat list is read: `unread` (50 chats, 149 KB) and a name that misses the map (100 chats, 306 KB to 68 KB) |

Plan decisions:

- The token goes only to the front door. `checkLink` accepts links under the front-door base only. Paging links the service sends under the old `ng.msg` base are rewritten to the front-door base, same path and query, before they are checked; any other host stays `ForeignLink`. M7.2 records which host the links name.
- The cache holds no token. It holds ids and names, so the file is created with mode 0600. Its path is `~/Library/Caches/teams-zig/cache.txt` (the owner's answer); tests never touch it.
- The format is text, one entry per line, tab-separated: `self <mri> <name> <upn>`, `person <1:1 chat id> <name>`, `chat <name, lower-cased ASCII> <chat id>`. A value holding a tab, a newline or another control character is not cached.
- Limits (Tiger Style): at most 1024 `person` entries and 100 `chat` entries (a full listing, which rewrites the map, has 100 chats), and values of at most 256 bytes. The file limit is computed from those, so a full cache at its longest lines always loads (gate round 1 found the first 256 KiB limit too small). Past a limit, new entries are dropped. A file that is too large or doesn't parse counts as empty and is rewritten.
- Writes are whole-file and atomic: a temporary file in the same directory, then a rename. A CLI run and the MCP server writing at once means the last writer wins, which a cache can afford.
- The cache is read at the start of each CLI run and each MCP call, so a deleted file takes effect at once.
- `scripts/teams-token.fish` deletes the cache file at each new sign-in, since a new token may be another account. teams-zig itself never deletes it, except to drop one bad entry (below).
- `whoami` (the command and the tool) always asks the service, since it is the check that the token works, and writes the `self` entry. Every other command takes `self` from the cache and asks only on a miss. `send` takes the display name from the same entry.
- The name map is written by a name lookup that misses, which lists your 100 newest chats. (`chats` doesn't write it: a name unique among `chats 5` could clash with an older chat, which a lookup would call ambiguous.) Only names that pick exactly one chat in that list are stored, so an ambiguous name still lists its chats and fails as now. A name the map doesn't have is looked up as now.
- A `chat` entry whose id answers 404 is dropped from the cache and the command fails with `NotFound`, whose hint says to run it again. Nothing is retried in the same run, for `send` or for reads; a rerun resolves the name fresh. All of `send`'s other checks stay: size, control characters, no retry.
- `person` entries are never stale in practice: a 1:1 chat's other person doesn't change. A cached name is used instead of a lookup; a lookup's result is stored.
- MCP: `McpRunner` keeps the `Client` between calls. On `TokenExpired` it reads the keychain again, builds a new client and, for a read tool, runs the call once more; `send` reports the error. On `ConnectFailed`, `SendFailed` or `ConnectionDropped` a read tool reconnects and runs once more; `send` reports the error, whose hint already says to check the chat. One retry at most, and the output buffer starts empty for it.
- gzip: `Accept-Encoding: gzip, identity`. A gzip body is decompressed into the same 8 MiB body buffer, so the limit is on the decompressed size; past it, `ResponseTooLarge` as now. Other encodings are still refused.
- MCP: a send on a connection idle for more than 30 s starts on a fresh one, since the service may have closed the idle connection and a send can't be retried (added while building M7.11; kept by the owner at the gate).
- MCP: whenever the runner opens a new client, the cache's `self` is forgotten first, since the new token may be another account's (owner's answer at the gate).
- CLI: a failed cache save prints one stderr line, "teams-zig: couldn't save the cache: <error>"; the MCP server stays silent (owner's answer at the gate).
- No change to the watchdog, the request limits or the tools' arguments and text.
- The version becomes 0.10.0.

### Chunks

1. **M7.1 front-door check.** One `whoami` GET through `https://teams.microsoft.com/api/chatsvc/{region}/v1/users/ME/properties`, token on stdin to curl, never in argv, files or output. Record the status and time only. *Needs the owner's go-ahead in the work session.* If it fails, M7.2 and M7.3 are dropped and the owner is told; the other chunks do not depend on the front door.
2. **M7.2 front-door base URL.** `Region.baseUrl` gives the front door. `checkLink` accepts it and rewrites old-base paging links to it. Tests with fake links: front door accepted, old base rewritten, other hosts refused.
3. **M7.3 front-door live read.** `whoami`, `chats 5`, and `messages 48:notes 250` (which follows a paging link) through the new base. Counts and times only; record the links' host.
4. **M7.4 gzip.** Ask for gzip; decompress with `std.compress.flate` into the body buffer. Tests on the decompress step with a fake gzip body, an oversize one and a broken one.
5. **M7.5 cache format.** A `Cache` type: parse and write the three kinds of entry, the limits, a bad line or file counting as empty. Tests with fake ids and names.
6. **M7.6 cache file.** Load from and save to the cache path: a missing file is an empty cache, mode 0600, atomic rename, the size limit. Tests use a temporary directory, never the real path.
7. **M7.7 your user from the cache.** `chats`, `unread`, name lookups and `send` take `self` from the cache; `whoami` refreshes it. `send <name>` asks at most once. Tests with a fake cache and no network.
8. **M7.8 1:1 names from the cache.** `otherPersonNames` uses cached names and stores lookups. Tests.
9. **M7.9 chat name to id.** `findChat` tries the map first; listings write it; a 404 drops the entry, with no retry. Tests, including an ambiguous name and a dropped entry.
10. **M7.10 sign-in deletes the cache.** `scripts/teams-token.fish` removes the cache file after it stores a new token.
11. **M7.11 MCP keeps its client.** `McpRunner` holds the client across calls, with the reconnect and the one retry for reads only. Tests with a fake runner path for each failure.
12. **M7.12 live read check and timings.** The speed report's four commands, CLI and MCP, three runs each, against its numbers. Reads only.
13. **M7.13 one live send by name.** One `send` to `48:notes` by its name through the cache, after the owner's go-ahead at that moment. Read back with `messages`; never retried.
14. **M7.14 0.10.0 and gate.** Version, CHANGELOG, README if the cache needs a line, then the milestone gate.

### M7.1 front-door check

On 2026-11-23, with the owner's go-ahead in the work session: one `GET /users/ME/properties` through `https://teams.microsoft.com/api/chatsvc/emea/v1`, the token on stdin to curl. HTTP 200 in 0.58 s (TCP 0.04 s, TLS 0.10 s), 20,581 bytes, the same body size as on the old host, where the first authenticated read took about 1.17 s. The switch (M7.2) goes ahead.

### M7.3 front-door live read

Reads only, temporary `HOME` with a warm cache: `whoami` 1.10 s, `chats 5` 0.48 s, `messages 48:notes 250` 0.49 s, `unread` 0.70 s, all exit 0. Paging links (`backwardLink`) come back under `teams.microsoft.com/api/chatsvc/emea/v1` already, so the old-host move in `frontDoorUrl` is only a fallback.

### M7.12 timings (before the front door)

On 2026-11-23, reads only, three runs each, with a temporary `HOME` holding a warm cache (the real cache path is first written by the owner's own runs). Speed report figures in brackets.

| Command | CLI | MCP (one session) |
|---|---|---|
| `whoami` | 1.04–1.13 s [1.30–1.96] | 0.54 s after the first call [1.34–1.52] |
| `chats 5` | 0.93–0.97 s [1.75–2.10] | 0.50–0.51 s [1.80–2.10] |
| `messages 48:notes 5` | 0.94–1.00 s [1.07–1.11] | 0.55–0.56 s [1.07–1.10] |
| `unread` | 1.11–1.52 s [2.31–2.71] | 0.84–0.85 s [2.21–2.52] |
| `messages <name> 1` | 1.02–1.09 s once cached (2.19 s on a miss) | |

The CLI still pays about 0.7 s per run to connect; the front door (M7.1–M7.3) is meant to cut that.

### M7.13 live send

On 2026-11-23, with the owner's go-ahead in the work session ("send to notes whenever you need"): one `send` to `48:notes`, text "M7 front-door send check: **bold**, `code`.", through the front door, your user from the cache. By id, not by name: the notes chat has no name (`chats` shows "(no topic)"), so it can't be named; the name path was checked live with `messages <name>` (M7.9). The message arrived once at 17:34, read back with `messages 48:notes 3` as typed. The command's own output wasn't captured by the agent's shell, so its "Sent" line and exit code weren't seen; nothing was retried. With the owner's go-ahead for one more ("you can send again if you need more info"), a second send, "M7 send check 2: output captured.", with stdout and stderr each in a file: exit 0, "Sent 17:35.", nothing on stderr, 0.51 s in all (one request: the front door, your user from the cache). Both arrived once.

### Out of M7

Parallel lookups. Paging sizes. A cache age limit. Caching message content. Any write but `send`.

## M7 gate

- **Round 1** (mr-review, STYLE.md and Tiger Style reviews of `3f85955..fda277a`). mr-review's blocker: a full cache (about 1.06 MB) was larger than the 256 KiB a load read, so it would be thrown away and refilled forever; the file limit is now computed from the line sizes, with comptime asserts and a full-cache test. Per the plan, a full listing now rewrites the chat-name map, so a name that became ambiguous is forgotten. The gzip drain reads at most one byte past the gzip stream (data there is `BadResponse`), and its comment is right about the footer. STYLE: `FoundChat` a union (3.1), `McpRunner.dropClient` apart from `deinit` (4.4), the client and its last use one optional (3.5), helper names with their caller's (1.6). Tiger Style: `fetch` under 70 lines (`fetchOptions`), pair and count asserts, split compound conditions, typed limits, units in names, explicit options, edge tests. Four findings went to the owner: a running MCP server keeping the old account after a sign-in, the silent cache-save failure, the 30 s send idle rule, and the longer parameter lists.
- **Round 2** (reviews of `fda277a..cb45033`). mr-review: `chat_count_max` is 100, the listing's size, asserted against `conversation_count_limit`; a listed name whose chat answers 404 is forgotten too; this plan's limits line. STYLE: a test's `catch unreachable` says why; `putEntry`'s count check is a guard again, written positively (`== count_max`), which Tiger Style's "handle the negative space" also asks. Tiger Style: `putSelf`'s nested checks, typed line sizes, `left_size`. `runOnce`'s nested send check stays nested (Tiger Style: no compound conditions).
- **Round 3** (reviews of `cb45033..c6a47e6`). mr-review: `file_size_max`'s comment said about 1 MiB after the chat limit fell to 100; it now says 586,180 bytes and a comptime assert pins that value. STYLE: `putSelf` compares through `putSelfUnchanged`, with guard clauses, instead of a four-deep nest (5.4); `FoundChat.NamedChat` owns both its id and its name in `findChat`'s arena (6.4). Tiger Style: `forgetStaleChat`'s comment covers listed names too; the full-cache test asserts the limits its keys rely on; `Named` is the noun `NamedChat`.
- **Round 4** (reviews of `c6a47e6..ab930b2`). STYLE 6.4: `findChat`'s comment says both the id and the name are owned by `arena`. mr-review and Tiger Style: nothing new.
- **Round 5:** all three reviews found nothing new. Gate passed. Four round-1 findings wait for the owner: a running MCP server keeping the old account after a sign-in, the silent cache-save failure, the 30 s send idle rule, and the longer parameter lists. M7 is resolved at 0.10.0 once those are answered (and any fix they bring passes the gate).

Owner's answers to the round-1 questions (2026-11-23):

1. A running MCP server keeping the old account after a sign-in: before the runner opens a new client, the cache's `self` is forgotten (73df194).
2. The silent cache-save failure: the CLI prints one stderr line; the MCP server prints nothing (STYLE 4.3).
3. The 30 s send idle rule: kept, and recorded as a plan decision above.
4. The longer parameter lists: no change in M7; STYLE 2.2 warns against a parameter-bag struct.
- **Round 6** (reviews of `c2812c8..d931dc5`, the owner's answers applied). mr-review: the stale-user mark moved from one call's local value to the kept client (`Kept.cached_self_stale`), cleared only after a save, so a failed load or save can't bring the old account's user back; the CHANGELOG mentions the CLI's stderr line. Tiger Style: `writeFile`'s options spelled out in tests. STYLE: nothing new. To the owner: with the 30 s rule, most MCP sends start on a new client and so ask for your user first (about 0.2 s more).
- **Round 7** (reviews of `d931dc5..0acc78b`). mr-review: a failed read of the home folder or cache file came back as an empty cache, so the stale mark was cleared while the file still held the old user; `forgetSelf` now always marks the cache to be rewritten, and the mark clears only when a home exists and the save worked. STYLE 5.1: the test's file options are inline. Tiger Style: nothing new. To the owner: a running MCP server with the old token can still write the old user back after a sign-in, which the CLI would then read.
- **Round 8** (reviews of `0acc78b..47f3440`). STYLE 5.4 and 5.2: the MCP save moved into `McpRunner.runOnceSave`, which returns early without a home or on a failed save, so `home` is unwrapped once; `saveCache` takes a home that is there. mr-review and Tiger Style: nothing new. To the owner (with Q5): Q6, a running MCP server with the old token writing the old user back after a sign-in.
- **Round 9:** all three reviews found nothing new. Gate passed. Q5 and Q6 wait for the owner; M7 resolves at 0.10.0 once they are answered (and any fix they bring passes the gate).

Owner's answers to Q5 and Q6 (2026-11-23):

- Q5, the extra user check on most MCP sends (about 0.2 s, from the 30 s rule and Q1): accepted, no change.
- Q6, a running MCP server writing the old account's user after a sign-in: before each call the server reads the token and region and compares them with its kept client's, in memory only; a difference drops the client, and the new one forgets the cached user. No token or hash is written to disk or printed. Reviewed before building: no flaw found; costs are two keychain reads per call, a prompt on every MCP call while the keychain is locked, and one narrow race (a call already running during a sign-in may save its old user once). Built in f02d980 and the next commit.
- **Round 10** (reviews of `f19f557..fc2c49b`, Q6 built). mr-review and Tiger Style: the `McpRunner` comments no longer say the keychain is read only on a reconnect, and list a new sign-in among the reasons the client drops. Tiger Style: `now_seconds` read where it is used, after the keychain reads; blank lines after the new `defer`s; `usesToken` asserts its token like `init`; no alias to the kept client in `connected`; tests for a token with a line break and a missing region. STYLE: nothing new.
- **Round 11** (reviews of `fc2c49b..8ddfd90`). Tiger Style: blank lines around the cache's allocation and `defer`s in `runOnce` and in the `readCredentials` test; that test's name and a top comment cover the cases it refuses. mr-review and STYLE: nothing new.
- **Round 12:** all three reviews found nothing new. Gate passed, with every owner question answered. M7 resolved at 0.10.0.

## M8: `teams-zig login` and a release on GitHub

Asked for by the owner on 2026-11-23. Two goals:

1. `teams-zig login` replaces `scripts/teams-token.fish`. It runs agent-browser as the script does, but parses its output in Zig, so a user needs no fish and no jq.
2. A standalone binary on the GitHub releases page of `orderrrr/teams-zig`. A user downloads it and runs `login`, the CLI and `mcp` with no Zig compiler.

The first plan (approved 2026-11-23) signed in with Microsoft's OAuth flows. The owner changed M8 on 2026-11-23: `login` wraps agent-browser, and the OAuth work moves to a later milestone, together with the embedded sign-in window. The owner approved this revised plan on 2026-11-23, with the answers below. The live sign-in (M8.7) and the push, tag and release (M8.12) each wait for the owner's go-ahead at that moment in the work session.

Owner decisions (2026-11-23):

- **Targets.** `aarch64-macos` only.
- **Publish.** A local build plus `gh release create`, run by the owner. No GitHub Actions workflow.
- **The script.** M8.7 deletes `scripts/teams-token.fish` and changes the line about it in `CLAUDE.md`.
- **Node.** `login` needs agent-browser, and Homebrew's agent-browser needs Node. The CLI, the MCP server and the release binary do not.
- **agent-browser version.** The README names the tested version, 0.43.0. Nothing pins a version.
- **agent-browser's browser.** The README lists `agent-browser install` as the user's step. Agents never run it.
- **For the later sign-in milestone, not M8:** the Teams desktop client id `1fec8e78-bce4-4aaf-ab1b-5451cc387264` (the owner knows security tools may flag it), and no automatic renewal on `TokenExpired`.

### How `login` signs in

The same steps as `scripts/teams-token.fish`, with the same names, so a profile that is already signed in keeps working:

1. Run `agent-browser --session teams-zig --headed --profile "~/Library/Application Support/teams-zig/browser" open https://teams.microsoft.com`. The profile directory is created first.
2. Tell the user to sign in in the browser window, and wait up to 300 s.
3. Every 2 s, run `agent-browser --session teams-zig network requests --json` and parse its output in Zig.
4. Take the skype token from the body of a `POST` to a URL ending in `/v1/skypetokenauth` (`skypetoken=<token>`), else from an `x-skypetoken` header (any case, with any `skypetoken=` prefix removed). Take the region from a URL that starts `https://{region}.ng.msg.teams.microsoft.com/` or `https://teams.cloud.microsoft/api/chatsvc/{region}/` or `.../api/mt/{region}/`. The region must be `amer`, `emea` or `apac`. Stop when both are found.
5. Run `agent-browser --session teams-zig close`, on success and on every failure.
6. Write `skype-token` and `region` to the `teams-zig` keychain service, delete the cache file, and print "Stored the skype token and region <region> in the login keychain."

### Plan decisions

- **agent-browser is a child process**, found on `PATH` as `agent-browser`. Arguments go in argv; nothing secret does. `--session teams-zig` replaces the script's `AGENT_BROWSER_SESSION` variable, so `login` sets no environment. If the binary is missing, `login` fails with a hint that names the install commands (`brew install agent-browser`, then `agent-browser install`).
- **The JSON contract** is what the script reads today: `.data.requests[]` with `method`, `url`, `postData` and `headers`. Parsing ignores other fields. Output that does not match fails `login` with an error that names agent-browser's version check (`agent-browser --version`), never the output. M8.1 records the shape from agent-browser 0.43.0 on a page with no sign-in.
- **Limits (Tiger Style).** One `network requests` output is at most 64 MiB; more fails `login` with `AgentBrowserOutputTooLarge`. The wait is at most 300 s, polled every 2 s. A token is at most 16 KiB.
- **No secret is printed.** Not the token, and not agent-browser's output, which holds it. Errors name what was missing ("no skype token seen in 300 seconds"), as the script's do.
- **Keychain write on stdin.** `login` runs `/usr/bin/security -i` and writes two `add-generic-password -U -A -s teams-zig -a <account> -w <value>` lines on its stdin, so the token is never in argv (the script puts it in argv today). `-U -A` as now, so the readers need no prompt (M1.7). Before the write, each value is checked for printable ASCII with no space, quote or backslash, since `security -i` splits its lines on those. `security -i` may exit 0 after a failed line (*not checked*), so `login` reads both items back through the existing reader and compares them; a mismatch is `KeychainWriteFailed`.
- **The cache file** (`~/Library/Caches/teams-zig/cache.txt`, M7) is deleted after each sign-in that stores a token, as the script does after M7.10. M7's front-door base URL and the MCP server's token check on each call stay as they are: a running server picks up the new token at its next call.
- **Hints.** Every error hint that says "run scripts/teams-token.fish" says "run teams-zig login", and so does `usage`.
- **Release targets.** `aarch64-macos` only. Minimum macOS is Zig 0.17's default, 15.0.
- **Release build.** A new `zig build release` step builds `aarch64-macos` with `-Doptimize=ReleaseSafe` into `zig-out/release/teams-zig` (renamed in the M8 gate, so the tar file holds `teams-zig`, as the README's install steps expect). When the target is macOS and not native, `build.zig` adds the SDK search paths from `std.zig.system.darwin.getSdk`. Plain `zig build` stays as now. The build machine needs Xcode or the Command Line Tools, as today.
- **Publish.** The owner builds locally and runs `gh release create`. Each release has `teams-zig-<version>-aarch64-macos.tar.gz` (tar keeps the execute bit, which a raw browser download loses) and a `SHA256SUMS` file.
- **Gatekeeper.** No Developer ID signing and no notarization: both need a paid Apple Developer account. The README tells users to run `xattr -d com.apple.quarantine` on a browser download.
- **README.** "Sign in" says `login` needs agent-browser, and how to install it: `brew install agent-browser` (Homebrew's formula needs Node), then `agent-browser install`, which fetches its browser.
- The version becomes 0.11.0.

### Facts checked on this Mac (2026-11-23)

From a copy of `HEAD` in a scratch directory; the repo was not changed.

- `zig build -Dtarget=aarch64-macos` and `-Dtarget=x86_64-macos` both fail today: "unable to find system framework CoreFoundation". With an explicit target, Zig does not look for the macOS SDK.
- With the SDK's `System/Library/Frameworks` and `usr/lib` added as search paths (path from `xcrun --show-sdk-path`), both targets build. `std.zig.system.darwin.getSdk` gives that path from `build.zig`.
- The `aarch64` binary is 1.3 MB, ad-hoc signed by the linker (`flags=adhoc,linker-signed`), links only CoreFoundation, Security, libSystem and libobjc, and has `minos 15.0`. It runs.
- The `x86_64` binary is 1.5 MB, `minos 15.0`, not signed. It could not run here: this Mac has no Rosetta ("Bad CPU type in executable").
- With a `com.apple.quarantine` attribute (as a browser download gets), the binary is killed at start (exit 137) and `spctl` says "rejected". After `xattr -d com.apple.quarantine`, it runs.
- The repo on GitHub is public, has no `.github/` folder and no releases. Local `main` is ahead of `microslopgithub/main`.

### Chunks

1. **M8.1 agent-browser output.** Run agent-browser 0.43.0 on `https://example.com` (no Teams, no sign-in), save `network requests --json`, and check it has the fields the script reads. Write the test fixtures from that shape, with fake tokens and fake URLs only.
2. **M8.2 find the token and region.** A function that takes one `network requests` output and returns the skype token and region it finds, if any. Tests: the POST body, the header (mixed case, with and without the prefix), each region pattern, an unknown region, neither, bad JSON, a token over 16 KiB.
3. **M8.3 run agent-browser.** Run it as a child with given arguments; read its stdout up to 64 MiB; report a missing binary, a non-zero exit and too much output as distinct errors. A seam lets tests fake it. Tests with the fake.
4. **M8.4 sign-in loop.** Open, poll every 2 s up to 300 s, stop when both values are found, always close. Tests with the fake runner and a fake clock: found at once, found late, time out, browser closed (non-zero exit), close after each failure.
5. **M8.5 keychain write on stdin.** `security -i` with the two lines, the value check, and the read-back. Tests use a throwaway service name and fake values, and delete what they write, as M1.4 does.
6. **M8.6 `login` command.** `teams-zig login` in `Command.parse` and `usage`; the loop, the write, the cache delete and the message. Hints name `teams-zig login`. Tests of the wiring with fakes.
7. **M8.7 live sign-in.** *Needs the owner's go-ahead in the work session; it writes the real keychain items.* `teams-zig login`, then `whoami` and `chats 3`. Counts only; no token values.
8. **M8.8 retire the script.** Delete `scripts/teams-token.fish`. README "Sign in" becomes `teams-zig login`, with the agent-browser install. The first paragraph of `CLAUDE.md` names `teams-zig login` instead of the script.
9. **M8.9 release step.** `zig build release` as above. Check the binary with `file`, `codesign -dv` and `otool -L`, and run it.
10. **M8.10 README install.** Download, check `SHA256SUMS`, `tar -xzf`, `xattr -d com.apple.quarantine`, put the binary on `PATH`, install agent-browser, `teams-zig login`, and `claude mcp add` with the installed path.
11. **M8.11 0.11.0 and gate.** Version, CHANGELOG, then the milestone gate.
12. **M8.12 first release.** *Owner step, after the gate.* Agents never push. The owner runs, from the repo:

    ```sh
    git push microslopgithub main
    git tag v0.11.0
    git push microslopgithub v0.11.0
    zig build release
    mkdir -p zig-out/dist
    tar -czf zig-out/dist/teams-zig-0.11.0-aarch64-macos.tar.gz -C zig-out/release teams-zig
    (cd zig-out/dist; shasum -a 256 teams-zig-0.11.0-aarch64-macos.tar.gz > SHA256SUMS)
    gh release create v0.11.0 --repo orderrrr/teams-zig --title v0.11.0 \
        --notes-file <the 0.11.0 part of CHANGELOG.md> zig-out/dist/*
    ```

    Then one check: download the asset with a browser, follow the README's install steps, and run `teams-zig` (it prints its usage).

### M8.1 agent-browser output

On 2026-11-23, agent-browser 0.43.0 (its Chrome 149, headless, a throwaway session) opened `https://example.com`, and a page script sent one `POST` with a fake body and a fake `X-SkypeToken` header. `network requests --json` gave `{"success": true, "data": {"lifecycle": {…}, "requests": [...]}, "error": null}`. Each request has `method`, `url`, `headers` (an object; names keep their case, so `X-SkypeToken` as sent), `requestId`, `resourceType`, `mimeType`, `status`, `timestamp` and `responseHeaders`. `postData` is a string on the `POST` and absent on each `GET`. These are the fields the script reads, so the plan stands. agent-browser warned that its Chrome is behind the current stable release; per the owner's answer, agents don't run `agent-browser install`.

### M8.7 live sign-in

On 2026-11-23, with the owner's go-ahead in the work session: `zig-out/bin/teams-zig login` opened Teams in the teams-zig profile, printed the sign-in note, and ended with "Stored the skype token and region emea in the login keychain." (exit 0). agent-browser was closed after. Then `whoami` printed 1 line and `chats 3` printed 3 lines, both exit 0. No token value was shown or recorded.

### Owner approvals in this plan

- agent-browser stays an outside tool (approved in M1.5), now run by `teams-zig login`.
- The keychain: the writes in M8.5's tests (fake values) and M8.7 (real).
- The live sign-in: M8.7, confirmed at that moment.
- Push, tag and release: M8.12, by the owner.
- `CLAUDE.md` and README changes: M8.8 and M8.10.

### Out of M8

Sign-in without agent-browser, for a later milestone: the device code flow, the authorization code flow with PKCE and a loopback or pasted redirect, the `authz` exchange, a `refresh-token` keychain item, and renewal with it. Developer ID signing and notarization. Homebrew for teams-zig. A universal (`lipo`) binary. Intel Macs. Linux or Windows. A GitHub Actions workflow. Bearer-token APIs (search, profiles). Personal Microsoft accounts. Any write to Teams.

An embedded sign-in window (`WKWebView` or `ASWebAuthenticationSession`) instead of the system browser: a candidate for M9 (the owner's answer, 2026-11-23).

### Sign-in protocol research (for the later milestone)

Read from docs during M8 planning. No request with a token was made.

- **Skype token from a Bearer token.** `POST https://teams.microsoft.com/api/authsvc/v1.0/authz` with `Authorization: Bearer <token>` and no body returns the skype token. Sources: `inspo/teams-api/.github/copilot-instructions.md` ("Gotchas"); AADInternals `Teams_utils.ps1` (<https://github.com/Gerenios/AADInternals/blob/master/Teams_utils.ps1>).
- **The authz answer.** `tokens.skypeToken`, `tokens.expiresIn`, `region` (for example `emea`), `partition` (for example `emea01`) and `regionGtms.chatService`. Source: fossteams `authz.go` (<https://pkg.go.dev/github.com/fossteams/teams-api/pkg>, 2022). *Not checked live:* the field names may have changed since 2022.
- **The Bearer token's audience** is `https://api.spaces.skype.com`. Source: AADInternals, and the inspo table of the two tokens.
- **Client id.** `1fec8e78-bce4-4aaf-ab1b-5451cc387264` is the Teams desktop and mobile client, a public client and a member of the "family of client ids" (FOCI). AADInternals uses it for the `api.spaces.skype.com` token. Sources: AADInternals; <https://raw.githubusercontent.com/secureworks/family-of-client-ids-research/main/known-foci-clients.csv>. The web client `5e3ce6c0-2b1f-4285-8d4b-75ee78787346` is a single-page app: its refresh tokens last 24 hours and its redirect goes only to the Teams web host, so it does not fit a CLI. Source: <https://learn.microsoft.com/en-us/entra/identity-platform/refresh-tokens>.
- **Device code flow.** `POST https://login.microsoftonline.com/organizations/oauth2/v2.0/devicecode` with `client_id` and `scope`. The answer has `device_code`, `user_code`, `verification_uri`, `expires_in` (900 s by default), `interval` and `message`. The client polls `/oauth2/v2.0/token` with `grant_type=urn:ietf:params:oauth:grant-type:device_code`. The errors are `authorization_pending`, `authorization_declined`, `bad_verification_code` and `expired_token`; RFC 8628 adds `slow_down`. A refresh token comes only if the scope holds `offline_access`. Source: <https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-device-code>.
- **Authorization code flow with PKCE.** `/oauth2/v2.0/authorize` with `code_challenge` and `code_challenge_method=S256`, then `/oauth2/v2.0/token` with `code_verifier`. A public client sends no secret. The redirect URI must be registered on the app; for `http://localhost` the port is ignored. The code lives about one minute. Sources: <https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-auth-code-flow>, <https://learn.microsoft.com/en-us/entra/identity-platform/reply-url>.
- **Redirect URIs of the Teams client.** `https://login.microsoftonline.com/common/oauth2/nativeclient` is in use with this client id (<https://cyberpress.org/steals-microsoft-entra/>). *Not checked:* whether a loopback `http://localhost` redirect is registered for it. M8.1 opened the authorize page with this redirect; the result was not recorded before M8 changed.
- **Refresh tokens** last 90 days by default (24 hours for single-page apps). Each use returns a new refresh token, which replaces the old one. Source: <https://learn.microsoft.com/en-us/entra/identity-platform/refresh-tokens>. So `refresh token → Bearer token → authz` renews the skype token, which lasts about 24 hours, with no new sign-in. *Not checked live.*
- **Conditional Access** can block the device code flow ("Authentication flows" condition), and Microsoft's page tells admins to block it where it is not used. Source: <https://learn.microsoft.com/en-us/entra/identity/conditional-access/policy-block-authentication-flows>. A device code sign-in also carries no device identity, so a policy that needs a compliant or joined device fails it too.
- **Detection.** Security tools flag sign-ins with this client id from unusual tools, because attack tools (TeamFiltration, token theft) use it. Sources: <https://www.elastic.co/guide/en/security/8.19/entra-id-sign-in-teamfiltration-user-agent-detected.html>, <https://cyberpress.org/steals-microsoft-entra/>. The script's sign-in looks like the Teams web client, so this risk is new in M8.
- **std has what the flows need.** `std.Io.net.IpAddress.listen` and `Server.accept` (loopback listener), `std.base64.url_safe_no_pad`, `Io.randomSecure`, and SHA-256 in `std.crypto`. Checked in the Zig 0.17.1 sources.
- **`/usr/bin/security -i`** reads commands on stdin until end of input (`man security`). So a token can go to the keychain on stdin and never in argv. The script puts it in argv today.

M8.1 of the first plan, run on 2026-11-23 with the owner's go-ahead, before M8 changed:

- `POST https://login.microsoftonline.com/organizations/oauth2/v2.0/devicecode` with client id `1fec8e78-…` accepted the v2 scope `https://api.spaces.skype.com/.default offline_access`. It answered `user_code`, `device_code`, `verification_uri` (`https://login.microsoft.com/device`), `expires_in` 900, `interval` and `message`.
- The check was stopped while it waited for the sign-in. No token was issued, `authz` and the refresh were not tried, and nothing was written to the keychain.
- The loopback redirect page (`http://localhost:8400`) was opened; its result was not recorded.

## M8 gate

- **Round 1** (mr-review, STYLE.md and Tiger Style reviews of `349edeb..a054511`).
  - mr-review: each agent-browser run now has a 60 s limit (`AgentBrowserTimedOut`), so a stuck daemon can't hang `login`; the `main.zig` comment that claimed a limit is now true. `close` runs after a failed `open` too, as the plan said ("on every failure"). The release binary is `zig-out/release/teams-zig`, so the tar file holds what the README's install steps use, and M8.12 now lists the exact commands. Stale "the script" lines in the README and `commands.zig` name `teams-zig login`. New tests: `isLogin`, a sign-in found at the first poll, a run past its time limit, and the close after a failed open.
  - STYLE: `SignedIn` keeps its allocator (6.3); the seam passes the caller's allocator to agent-browser runs, so one allocator allocates and frees the output (6.1, 6.4); helper names carry their caller's (`findRegionName`, `signInClose`, `writeStorable`, 1.6); the test cleanup warns, naming the item, when a delete fails (4.3); `catch unreachable` and `catch return` say why.
  - Tiger Style: `login.zig` puts `login` first, then `signIn`, the runner and `find`; typed limits; `@divExact` for the poll count; `keychain.read` takes an `ItemName` struct, so service and account can't swap; `write` asserts its service name; `signIn` asserts the token's length; a comptime assert ties `token_size_max` to the keychain's limit; the JSON parse has `max_value_len`; library calls in new code pass every option; `runLogin` passes the poll defaults; `writeStorable` is a `switch`, not compound conditions.
  - To the owner: one output agent-browser gives that doesn't parse ends the sign-in (the script polled on); the first poll comes after 2 s and run time isn't counted, so the wait can be longer than the "300 seconds" shown; a failed cache delete exits 1 with no "Stored" line; keychain calls still have no time limit, so an unlock dialog can wait; `xcrun` runs at each `zig build` (about 5 ms); arena copies of escaped JSON strings aren't zeroed.
- **Round 2** (the same three reviews of the round-1 fixes, `a054511..1a12771`).
  - mr-review: the 60 s agent-browser limit was a duration, which std restarts at each read, so a run that printed now and then never timed out. It is now a deadline on the whole run, with a test where the child prints every 0.4 s past a 1 s limit. Waiting for the child's exit after its output ends still has no limit (std's `run` has none there).
  - STYLE: no new findings.
  - Tiger Style: `parse_options` names `parse_numbers`; `keychain.read` uses `name`'s fields with no copied locals; `ItemName` (32 bytes) is passed as `*const`; the first-poll test sits with the other `signIn` tests; `writeHint`'s `seconds` is `wait_seconds`.
  - To the owner, added to round 1's list: a run that times out or gives too much output frees its partial stdout, which may hold the token, without zeroing it (std's `run` frees it).
- **Round 3** (the same three reviews of `d3f04dc`).
  - mr-review: the "too much output" test shared the 1 s runner, so on a busy machine the deadline could come before 64 MiB arrived; it now has its own runner with 30 s. `login` and `signIn` take their options as `*const`, as `ItemName` does (Tiger: more than 16 bytes).
  - STYLE: no new findings.
  - Tiger Style: `ChildAgentBrowser.run` asserts `run_seconds_max > 0`, since 0 would make every run look stuck.
- **Round 4** (the same three reviews of `f813733`).
  - mr-review: `runLogin` takes `*const std.process.Init`, like the options below it (Tiger: more than 16 bytes); `serveMcp` keeps its M6 shape, outside M8. In the runner test, every run that should end on its own uses the 30 s runner; only the two that should hit the limit use the 1 s one.
  - STYLE and Tiger Style: no new findings.
- **Round 5** (the same three reviews of `244d5c4`): STYLE and Tiger Style found nothing new; mr-review found nothing to fix, and one nit no rule covers (the `ChildAgentBrowser` test's name doesn't mention the timeout checks), which goes to the owner. **Gate passed.** M8 resolves after the owner's answers to the parked items and the release (M8.12).
- **The owner's answers to the parked items** (2026-11-24):
  - A, B, C, E: kept as they are (decided by the comms agent, since each recommendation was clearly best): an output that doesn't parse ends the sign-in; the wait may run a little past the "300 seconds" shown; a failed cache delete exits 1 with its hint; `xcrun` runs at each `zig build`.
  - D: keychain reads give up after 120 s with `KeychainLocked` and the hint "Is the login keychain locked? Unlock it and run the command again."; writes keep no limit. A test runs a stand-in that sleeps, with no real keychain (`b086a19`).
  - F, G: kept (the owner's answer): escaped JSON copies and the partial output of a timed-out or oversized run are freed without zeroing.
  - H: the `ChildAgentBrowser` test's name names its timeout checks (`b7f28a5`).
- **Round 6** (the same three reviews of `959cb4e..64b0829`: answers D and H).
  - mr-review: two comments that still said a keychain read has no limit now say 120 s, and why writes have none; the CHANGELOG names the 120 s limit; the test's stand-in uses `exec sleep 5`, so no `sleep` outlives it. No rule covers these; each fixes the agent's own new change with no behaviour change, so they were applied and reported, not asked. Not changed: a laptop sleep during a read might end the 120 s early (unverified; the hint says to run again).
  - STYLE: the test's path is a stack buffer, not an allocation (6.5).
  - Tiger Style: `readUsing` and `ChildAgentBrowser.run` assert their program path isn't empty.
- **Round 7** (the same three reviews of `ee7409a`).
  - mr-review: `login` builds the profile path in a stack buffer too (STYLE 6.5, as round 6 did in the test), so it has no allocation or `OutOfMemory` arm; the `main.zig` comment names `read_seconds_max` instead of repeating "120 s".
  - STYLE and Tiger Style: no new findings.
- **Round 8** (the same three reviews of `4bb8357`): no new findings from mr-review, STYLE or Tiger Style. **Gate passed again** after the owner's answers. M8 resolves after the release (M8.12).

### M8.12 first release

On 2026-11-24, with the owner's go-ahead in the work session ("you have my permission to run it.. all of this"): pushed `main` (`af5afeb..ffe1d9d`), tagged and pushed `v0.11.0`, ran `zig build release`, and published <https://github.com/orderrrr/teams-zig/releases/tag/v0.11.0> with `teams-zig-0.11.0-aarch64-macos.tar.gz` (631,568 bytes) and `SHA256SUMS`. The first `gh release create` failed with HTTP 408 on the asset upload and left no release behind; one retry succeeded. Check: the README's `curl` steps downloaded both files, `shasum -c` passed, the tar held `teams-zig`, it ran, and `mcp` reported 0.11.0. A `curl` download gets no `com.apple.quarantine` attribute (only `com.apple.provenance`), which settles the plan's open point; a browser download was not tried. **M8 resolved at 0.11.0.**

## 0.12.0: link text, link spoofing and 8-bit C1 bytes (owner-approved fix pass; first planned as 0.10.1, then 0.11.1)

Approved by the owner on 2026-11-23 as "0.10.1", to follow M7; released as 0.11.1 after M8. Test-first, on `main`, with its own gate. None of the fixes was done before (checked 2026-11-24).

1. **`send` link text.** `Inline.nextLink` (`teams_html.zig`) looks for `](` across the whole line, so `[x] and [y](https://z.example)` sends the link text "x] and [y". It stops at the first `]` now. The test checks the HTML `send` produces, not only the round trip.
2. **Display link spoofing.** (a) `Tag.attribute` (`html.zig`) matches `href=` inside another attribute's quoted value; it walks the attributes in order now. (b) `markdown.zig` writes link text without escaping `[`, `]` and `)`; it escapes them now.
3. **Lone 8-bit C1 bytes.** `text.writeVisible` and `controlLenAt` show a lone byte from 0x80 to 0x9F (not part of valid UTF-8) as `\xNN`. Callers step over whole UTF-8 characters, so a continuation byte inside a valid character is not shown. `send` refuses such a byte too, which closes the M6 gate's open point.

Not fixed, by the owner's answer: cosmetic rendering limits (marks around `<pre>`, `</codex`, list continuation lines, list start numbers, nested quotes). They go in the CHANGELOG as known limits.

Chunks: 0.11.1.1 link text; 0.11.1.2 attributes in order; 0.11.1.3 link text escapes; 0.11.1.4 lone C1 bytes (display and `send`); 0.11.1.5 version, CHANGELOG with known limits, gate.

## 0.12.0: CommonMark conformance (owner goal, approved 2026-11-30)

The owner's goal for 0.12.0: `send` and `messages` conform to CommonMark 0.31.2, with this project's own parser and no third-party library (`cmark-gfm` declined). 0.12.0 holds until it conforms.

Measured at `d761297`, all 652 spec examples: `send` matched 192 exactly (220 allowing its line breaks and kept blank lines); emphasis 113 of 132, but lists, block quotes, setext headings, indented code, tabs, reference definitions and images near zero, as `send` reads blocks line by line. `messages`' Markdown read back as CommonMark gave the same HTML for 390.

**Deliberate differences, by the owner's answers.**
- D1 Code fences only at a line start, as CommonMark. Ends the 0.8.0 "``` anywhere on a line" rule.
- D2 A new line in a paragraph is a line break (`<br>`), not a soft break. Kept.
- D3 Blank lines kept as `<p>&nbsp;</p>`. Kept.
- D4 Headings `#` to `######` and setext headings, as CommonMark. First one live send to `48:notes`, confirmed by the owner at the time, to see how Teams shows `<h4>`–`<h6>`. Result (2026-12-01, the comms agent's live send to `48:notes` at 14:41): Teams draws `<h4>` as a bold heading, but `<h5>` and `<h6>` as plain text joined on one line. The owner chose: `send` writes `#####` and `######` as `<h4>`. Spec examples 62 and 72 are listed as deliberate D4.
- D5 An image is sent as a link to it, with the alt text as the link text.
- D6 Raw HTML, inline or as a block, stays escaped text.
- D7 Links only to `http`, `https` and `mailto:`.
- D8 `~~` strike kept (a GFM extension); the spec examples it changes are listed as deliberate.
- D9 Control characters and lone C1 bytes still refused.
- D10 Tables out of scope.
- D11, D12 Indented code, tabs, lazy continuation lines, entities, autolinks, reference links and hard breaks as CommonMark.
- D13 A mark that starts or ends at punctuation beside a letter stays a `messages` known limit.
- D14 (answered 2026-11-30, gate round 7) A fence's info string: one word names the language and is dropped; longer text stays as the code block's first line, as the 0.8.0 rule had it, so no typed word is lost. Spec examples 143 and 146 are listed as deliberate.
- D15 (answered 2026-11-30, via comms) A link or image with no text, `[](…)` or `![](…)`, stays text, as since 0.10: an `<a>` with no text can't be seen or clicked in Teams. Spec examples 484, 487 and 581 are listed as deliberate.

**Tests.** `lib/md/src/spec/spec-0.31.2.json`, the spec's examples, checked in with a CC BY-SA 4.0 notice (`lib/md/src/spec/NOTICE`; under `src`, as `@embedFile` reads only inside the module) and read with `@embedFile`. One test runs every example through `writeMarkdownAsHtml` and compares with the spec's HTML in Teams' names (`strong` → `b`, `em` → `i`, `<pre><code>` → `<pre>`, `<hr />` → `<hr>`), with D2 and D3 applied. Examples that don't match yet are listed by number with a reason, "pending A2" or "deliberate D5"; the test fails if a listed example passes or an unlisted one fails. Each chunk first takes its examples off the list (red), then makes them pass. At the end only deliberate ones stay listed. The link examples' relative addresses need D7 relaxed in the test: `writeMarkdown` takes the link policy (`.web` for `send`, `.any` for the test), decided at the boundary.

**Design.** A new `lib/md/src/Blocks.zig` reads a message into blocks as the spec's appendix "A parsing strategy" does (open containers, lazy continuation, then leaf blocks), into fixed arrays: blocks, and the paragraph and heading text with container prefixes taken off. `teams_html.zig` writes the blocks; inline text is read per paragraph, not per line, with `\n` written as `<br>` (D2). Limits, as for links: the message at most `send`'s 16 KiB, a nesting depth and a block count, past which the rest is text.

**Chunks** (test-first; a full test run before each commit; the gate after each phase):
- A0 the spec test, its list and the link policy (all of today's failures listed, so it starts green).
- A1 containers: paragraphs, blank lines, block quotes, lazy continuation; inline text per paragraph.
- A2 list items and lists (indentation, tight and loose, start numbers).
- A3 ATX and setext headings, thematic breaks.
- A4 fenced code at a line start (D1) and indented code.
- A5 tabs.
- A6 link reference definitions.
- B1 entities and numeric references; B2 the rest of backslash escapes, hard line breaks; B3 autolinks; B4 links in full (titles, reference links, D7); B5 images (D5); B6 raw HTML (D6); B7 code span edges.
- Decided while building: A1–A5 land as one chunk, as the new block parser replaces the line reader in one piece (a half of it would break `send`'s headings, lists and code). A6 moves to phase B, beside B4: reference definitions matter only with reference links.
- C1 `messages` escapes literal markers in text; C2 `<hr>`; C3 loose lists and items with several paragraphs; C4 images and link titles; C5 `<h4>`–`<h6>`. Read back through `send`'s own parser once it conforms.

## 0.12.0 gate

- **Round 1** (mr-review, STYLE.md and Tiger Style reviews of `62df671..c779e8c`).
  - mr-review: a `\` in link text now gets a `\` too, so `fake\](…)` can't cancel the escapes and end the link; an emoji's `alt` inside a link goes through the same escapes (it was written with `writeDecoded`). New tests for both, and for a character cut off at the end of the text (its continuation byte shows as `\xNN`).
  - STYLE 1.6: `controlLenAt` and `characterLenAt` are now `nextControlLen` and `nextControlCharacterLen`, after their one caller.
  - Tiger Style: `Tag.attribute` loops while text is left and asserts each pass shortens it; it asserts its name holds no `=` or whitespace; `attributeValue` asserts what it returns; `AttributeValue.len_written`, `Control.index` and `nextControl`'s index are `u32`; `nextControl` and `writeVisible` assert the lengths they step by; `nextControlCharacterLen` uses `utf8ValidateSlice`.
  - To the owner: (a) `send` can't read back link text that `messages` escaped: `[a\]b](url)` goes out as plain text, and `[a [b](url)` links "a [b"; (b) before this pass, a link's target is written without escaping `)`, so a crafted `href` can end the shown target early.
- **Round 2** (the same three reviews of `21aef12`).
  - mr-review: inline code inside a link is written with no escapes, since code reads none and a code span binds tighter than the link; round 1's `\` escape had doubled a `\` there. A test pins it. No rule covers this; it fixes the agent's own round-1 change, so it was applied and reported.
  - STYLE 4.5: `Tag.attribute` drops an assert that only repeated `attributeValue`'s. `nextControl`'s size comment names the real limits (8 MiB bodies, 256 KiB MCP requests, argv).
  - Tiger Style: `nextControlCharacterLen` states its check positively; `Tag.attribute`'s progress length is `u32`.
- **Round 3** (the same three reviews of `aed5cf3`).
  - mr-review (blocker): round 2's unescaped code inside a link let a message fake a link again, since a code span can end early (a run of 16 backticks, as long as the capped fence, or a look-alike `</codex>`). The exception is gone: code inside a link is escaped like other link text, and a `\` shows doubled there (cosmetic). Tests pin both ways out. The agent's own round-2 change caused it, so it was reverted without asking.
  - Tiger Style: a comptime assert that every link-text escape byte is ASCII, so a split before one never cuts a character; `Reader.next`'s progress length is `u32` too.
  - STYLE: nothing new (its note on the doc comment is settled by the revert).
  - Deferred, to the owner: a link that closes while inline code is still open writes `](href)` inside the code span, so the link doesn't render. (Corrected in round 6: the same layout could give a fake target; round 6 fixes it.)
- **Round 4** (the same three reviews of `9e58afb`).
  - mr-review (blockers, all within fix 2b: link text can't fake a link): a backtick in link text could open a code span, and a `&lt;` raw HTML, that swallowed the real `](href)` while text after `</a>` supplied a fake one; `messages`' own `[image]` inside a link could become a nested link through a typed reference definition. `link_text_escapes` adds `` ` `` and `<`; entity replacements and `[image]` go through `textWord`. Tests for each. Checked by rendering the output with pandoc (CommonMark): every probe now links to the real target.
  - Tiger Style: the comment says a run as long as the capped fence (16) ends a code span, not a longer one; the test builds `ticks_16` with `@splat`.
  - STYLE: nothing new.
  - Deferred, to the owner (old behaviour): text in a link after a `<br>` gets no block-marker escape, so a `` ``` ``, `>`, `---` or `#` there can break the link or open a code fence that hides the rest of the message.
- **Round 5** (the same three reviews of `01ca076`).
  - mr-review (blocker, fix 2b): a look-alike `</code` (`</codex>`, or inside an attribute) stopped the fence count, so code inside a link could still end its span early and swallow the real target. Instead of patching the count again, inline code inside a link is now written as escaped text with no code span, which closes the whole class. Cost: code inside a link loses its backticks (cosmetic). Tests for `</codex>`, an attribute holding `</code`, and a 16-backtick run.
  - STYLE and Tiger Style: no new findings.
- **Round 6** (the same three reviews of `bfd7279`).
  - mr-review (blocker, fix 2b): code that opened before a link still overlapped it: closing inside the link wrote a raw backtick there, and code around the link hid its real `](href)` (both rendered by pandoc with the fake target). A link now closes any open code first, so no code span overlaps a link. Also, a `<pre>` inside a link is escaped text with no fence, since the fence could end early and turn the link's `](href)` into a fence's info string. Tests for both; pandoc shows no link to a fake target. A look-alike `</codex>` still breaks the code's own span there (a known limit), but no link points at the fake target.
  - mr-review / Tiger: comments say "a run as long as the capped fence (16)"; the test comment no longer repeats `tagMarkOpen`'s.
  - STYLE and Tiger Style: no new findings.
- **Round 7** (the same three reviews of `42d9af4`).
  - STYLE 5.2: opening a link calls `closeMark(.code)` directly, since it does nothing when no code is open.
  - Tiger Style: paired asserts for round 6's invariants: `tagMarkOpen` asserts no code is open when a link opens; `tagOpenCodeBlock` asserts no link is open.
  - mr-review (blocker, fix 2b, to the owner): the link's target is written bare, so a space, `&nbsp;` or a line break in an `href` makes the inline link invalid, and a typed `[click]: https://fake.example` line elsewhere in the message then supplies the target (pandoc renders the fake one). Same root as the parked `)` item. Not fixed yet: put to the owner with the choice below.
- **The owner's answer on link targets** (2026-11-24): option 1. `messages` writes a link's target as `[text](<target>)`, with a `\` before `<`, `>` and `\`, and with tab, CR and LF dropped, as browsers drop them. In CommonMark only those characters matter inside `<…>`, so nothing in a target can end it early or make the link invalid. This closes round 7's route (a typed `[text]: …` line supplying the target) and the parked `)` item. Tests for a space, `&nbsp;`, a line break, a `)` and `<`, `>`, `\`; pandoc renders each with the real target. The `send` round-trip tests now expect the angle-bracket form.
- **Round 8** (the same three reviews of `42d9af4..ce4043d`).
  - mr-review (blockers, fix 2b; whether Teams sends each form is not checked): (1) a raw `<` in an `href` was read as a tag and cut the shown target, so `https://real.example<@fake.example/` showed real.example while a browser goes to fake.example; values are now read with `Reader.nextInValue`, which reads no tags. (2) A `>` inside a quoted value ended the tag early; `Reader` now ends a tag at the first `>` outside a quoted value (a quote opens a value only after `=`, as in a browser). (3) A second `<a>` inside a link kept the first target; it now closes the first link, as a browser does. (4) CommonMark decodes `&#104;` in a target, so `&` in a target gets a `\` too. Tests for each; pandoc shows the target a browser would follow. `html.writeDecoded` had no caller left and is removed; emoji `alt` values are read with `nextInValue` too.
  - STYLE 1.6 / Tiger Style: `writeLinkTarget` is `closeMarkLinkTargetRun`; its escapes are a named constant with a comptime ASCII assert; its `switch` names each escape and makes any other byte unreachable; the target comment reads the right way round.
- **The owner's choice** (2026-11-24): stop the fake-link search after round 9. A fake-link route matters only when a program renders `messages` text as Markdown, and only for HTML that Teams may never let a sender produce. All fixes so far stay. Fake-link routes found from round 9 on are not fixed; they go in the 0.11.1 CHANGELOG as known limits. Other findings are still fixed under the gate rules, and rounds repeat only until a round finds nothing new apart from fake-link routes.
- **Round 9** (the same three reviews of `4927530`).
  - mr-review, not a fake-link route (fixed): round 8's tag end opened a quote after any `=`, so `x=y="`, a comment `<!-- x=" -->` or `data-x=a="` swallowed the text after the tag (a message lost "two", "three…", or most of a line). `Reader` now follows the browser's states for a start tag: a quote opens a value only right after an attribute's `=` (spaces allowed); a comment ends at `-->`; an end tag or other `<!`/`<?` markup ends at the first `>` (corrected in round 10: end tags read quoted values too). Tests for each.
  - mr-review, fake-link routes (known limits, not fixed): an entity in a target that a browser decodes (`&#64;`, `&commat;`, or `&#64` with no `;`) now shows literally, since round 8 escapes `&`; `Tag.attribute` skips `<a/href=…>` and `href = "…"`, so a later `href` gives the shown target.
  - STYLE 1.6: `tagEnd` and `parseTag` are `nextTagEnd` and `nextTagParse`, after their caller.
  - Tiger Style: `nextInValue` returns a `ValueToken` (text or entity), so its callers need no `unreachable`; `nextTagEnd` returns `u32` and its states are one `switch`; `nextText` asserts its markup holds `&`; `tagMarkOpen` asserts no link is open when one opens.
- **Round 10** (the same three reviews of `579910f`).
  - mr-review (regressions from round 9, not fake-link routes, fixed): a comment written `<!-->`, `<!--->` or ended by `--!>` didn't end, so the rest of the message was dropped; an end tag holding a quoted value (`</b x=">">`) ended at the first `>` and garbled the text after it. Comments now end at all three forms; an end tag reads its attributes as a start tag does. Vertical tab no longer counts as whitespace in a tag, as in HTML. Tests for each, plus an unterminated comment, `<!DOCTYPE>` and `<?…>`. Checked against parse5 by the reviewer with 20,000 random inputs: outside these forms, round 9 regressed nothing.
  - STYLE 3.4/3.5/5.2: the quote byte is no longer a sentinel beside the state (`quoted_double`, `quoted_single`), and the duplicate "after attribute name" state is gone.
  - Tiger Style: no compound conditions in the states; the tag end stays `u32` at its call; `nextTagEnd` asserts its result is a `>` and `nextTagEndStart` its preconditions.
  - Deferred (old behaviour, not made worse): a `<` that starts no tag (`a < b`, `<3`) is read as a tag and hides text; Teams sends a typed `<` as `&lt;`.
- **Round 11** (the same three reviews of `b73f24c`). The reviewer's differential test against parse5 (40,000 inputs) and a 2,000,000-input crash fuzz found no regression or crash.
  - mr-review: HTML whitespace is one constant, `html.whitespace`, used by the tag end, `Tag.attribute`, attribute values and text collapse; so a vertical tab in an emoji's `alt` no longer cuts it short. A test pins `</1 …>`, which ends at the first `>`. Deferred (old behaviour): CDATA inside `<svg>` or `<math>`, and a `</` at the very end, which is dropped.
  - STYLE 1.6: `nextTagEndFind` is folded back into `nextTagEnd` as a labeled block, so its callees keep their names; `nextTagEndState` is `nextTagEndStartState`; `isHtmlWhitespace` is gone (finding above).
  - Tiger Style: `Reader.next` branches on found or not found, so no count is used as an index; the comment search is `u32` with progress asserts and says why it steps by one; `nextTagEndStart` asserts it starts at a `<` or `/`.
- **Round 12** (the same three reviews of `ed67ff6`): nothing new from STYLE or Tiger Style; mr-review found nothing new (its differential tests against parse5: no text change, and 159 attribute values fixed with no regression), only a nit no rule covers (two returns in `Reader.next` that differ only in where the tag ends; the STYLE pass judged merging them no simpler). **Gate passed.** Open for the owner: (a) `send` can't read back link text that `messages` escaped; (d) block markers after `<br>` inside a link. 0.11.1 waits for the owner's go-ahead to push and release.
- **The owner's answers to (a), (d) and (e)** (2026-11-24): (a) fixed in 0.11.1: `send` reads what `messages` writes, a `\` before punctuation in link text and an `[text](<target>)` target with its `\` escapes (an `<…>` target may hold spaces; the http/https rule, the size checks and the control-character check stay). A round-trip test sends HTML through `messages` and back through `send` and expects the same HTML. (d) a known limit in the CHANGELOG. (e) the `&` escape stays (the stop rule).
- **Round 13** (the same three reviews of `aca0504`).
  - mr-review: an unescaped `[` in link text now ends that link's text, as in CommonMark, so `[a [b](url)` links "b" (the second half of (a); `messages` writes a `[` in link text as `\[`); this also stops each `[` scanning to the end of a long line. A bare target is sent as typed again, as before; only an `<…>` target is unescaped. An `<…>` target may hold a space but not a tab or line break. `nextEscape` uses the same `escapeLen` as links. The CHANGELOG says link text goes as plain text. The reviewer's fuzz (200,000 HTML links through both writers) found no other failure.
  - STYLE 1.6 / 3.4 and Tiger Style: the target's form is a tagged union (`bare` or `pointy`), so `nextLinkAllowed` takes no flag and the whitespace check sits in the bare branch; `writeUnescaped` is `nextLinkWriteUnescaped`; `nextLink` asserts the target's length and that the line index stays in bounds; tests for a `\` before a letter, an escaped `]` or `>`, a `[` in link text, a bare target with a `\`, and a tab in an `<…>` target.
  - Known limit (fake-link route in `messages`, not fixed): a raw backtick in plain text before a link can pair with a `` \` `` in the link text.
- **Round 14** (the same three reviews of `b7982b0`). The reviewer's fuzz: 0 round-trip failures in 400,000 links, and 0 differences from 0.11.0 in 300,000 typed lines without `[`.
  - STYLE and Tiger Style (comments and tests): the test for a `\` at the end of the line now has one (`[x\`); `nextLinkTextEnd`'s doc names the `[` stop; a bare target's doc says "no whitespace"; the whitespace an `<…>` target refuses is a named constant, with a comptime check that it is all whitespace but the space and a comment on why.
  - mr-review: an `<…>` target with only spaces after the scheme is no address (a test pins it).
  - To the owner (design, no rule covers it): link text holding a matched `[…]` pair, as in `[see [1]](url)`, now goes out as text; 0.11.0 and CommonMark send a link. Counting bracket depth alone would reopen a fake-link route through `messages` output.
- **Round 15** (the same three reviews of `ca89441`): STYLE nothing new; mr-review nothing new (a comment nit); Tiger Style: two comments give their full reason (why vertical tab and form feed are refused in an `<…>` target; why something but spaces must follow the scheme). Comment-only fixes. The bracketed-link-text question waits for the owner.
- **The owner's answer on bracketed link text** (2026-11-24): `send` parses links exactly as CommonMark does. `linksFind` makes one pass per line with a bracket stack, as CommonMark's "look for link or image" step: brackets in link text pair up; a code span or a `\` escape binds tighter than a bracket; a link can't hold a link, so every `[` open when a link is found is text (so pasted `messages` output can't send a fake target); destinations follow CommonMark (`<…>`, or bare with paired or escaped parentheses, with `\` escapes in both; spaces or tabs around; an optional title, parsed and dropped). Link text is written with its own inline markup. Kept: the http/https rule, the size checks and the control-character check. Decisions (in the CHANGELOG): an empty link text stays text (an invisible link); `[` deeper than 32 is text; at most 2048 links per line. Tests from the CommonMark 0.31.2 spec's link examples 482–525 (addresses made web ones), checked against the spec's expected HTML.
- **Round 16** (the same three reviews of `533bcf3..815f79e`).
  - mr-review (blockers in `send`, fake targets from pasted `messages` output, all pandoc-checked): (1) an inner link `send` won't send (a `mailto:` target, or empty text) freed the outer `[`, which then linked to a fake target; (2) brackets inside a link's target were searched, so a `mailto:` target holding `[see](https://fake…)` sent that; (3) past the depth limit, the outer `[` could still link to a fake target. Now every link CommonMark finds counts as a link (it holds the outer `[` and its target is skipped), and only links with text and a web address are kept; past the depth limit, the rest of the line is text. Tests for each. The CHANGELOG names the depth and count limits.
  - STYLE 5.4 / 2.2 and Tiger Style: the finder is a `LinksFind` state struct, with the `]` case a method that returns early; `Link` holds `u32` offsets (20 bytes, asserted), and `link_count_max` (1,280) is sized from `send`'s 16 KiB with a comptime assert in `commands.zig`; the sort is gone (links are found in order, asserted); `nextLink` asserts it passes no link and checks the link it writes; preconditions asserted; the `<…>` loop is bounded; names follow the caller (`linksFindAllowed`, `linksFindTarget…`); `Inline.writeAll` is the one drive loop.
- **Round 17** (the same three reviews of `b053d10`).
  - mr-review (blocker, a crash, not a fake link): a link `send` doesn't make (a `mailto:` target or empty text) was left for `Inline` to read as plain text, so a backtick in its target opened code that ran past the next link, and `nextLink`'s assert aborted `send` (ReleaseSafe). Now every CommonMark link is listed with `kept`; one not kept is written as text, its target escaped with no markup, as CommonMark reads a target. Past the count limit the rest of the line is text, so no listed link follows an unlisted one. Tests for a backtick in a `<…>` target, in a title, and in an empty-text link.
  - STYLE 2.3 / 6.5: `Link.sendable` is a method; the count-limit test builds its line at comptime.
  - Tiger Style: `linksFindAt` takes a `LinkBrackets` struct, so open and close can't swap; no alias for the address end; `LinkTargetUrl`'s fields are `url_start`, `url_end`, `end`; asserts on the bare finder's precondition and on the address range; `link_shortest` is the one source for the comptime bound and the test, which counts that exactly `link_count_max` links are written.
  - The gate pauses here for the owner's move of the Markdown code into `lib/md`.

### Move of the Markdown code into `lib/md` (plan approved by the owner, 2026-11-24)

Asked for by the owner on 2026-11-24, inside this release, which ships as **0.12.0** (the owner's answer): the fix pass, CommonMark links in `send`, and this move. The gate paused after round 17 (`48d164a`) and runs again on the moved code.

**Files that move** (checked in the code: each imports only `std` and the others in this list; none imports a Teams type, the keychain or the network):

| From | To | What it is |
|---|---|---|
| `src/chat/html.zig` | `lib/md/src/html.zig` | the HTML reader (`Reader`, `Tag`, `whitespace`) |
| `src/chat/markdown.zig` | `lib/md/src/markdown.zig` | Teams HTML to Markdown (`messages`) |
| `src/chat/teams_html.zig` | `lib/md/src/teams_html.zig` | Markdown to Teams HTML (`send`) |
| `src/chat/text.zig` | `lib/md/src/text.zig` | `writeVisible` and `nextControl` (all of it; nothing in it is Teams-only) |

Their tests move with them, inside each file, including the CommonMark spec examples and the round-trip tests. The repo has no fuzz tests (the reviewers' fuzz runs were scratch files), so none move; question 2 below.

**Stays in `src/`**: `src/chat/Message.zig` (a Teams message type, which calls the conversion) and everything else. `src/chat/root.zig` drops its four re-exports.

**New in `lib/md/`**: `build.zig` (a module `md` and a `test` step) and `build.zig.zon` (name `.md`, version `0.1.0`, `.dependencies = .{}`, the `.fingerprint` and `.paths` Zig 0.17 requires). `cd lib/md && zig build test` runs only its tests.

**Public interface** (`lib/md/src/root.zig`, re-exports only, STYLE 1.3):

- `writeMarkdownAsHtml(writer, markdown)`: Markdown to Teams HTML, for `send` (today `teams_html.writeMarkdown`).
- `writeHtmlAsMarkdown(writer, html)`: Teams HTML to Markdown, for `messages` (today `markdown.writeHtml`).
- `writeVisible(writer, bytes)` and `nextControl(bytes)`: control characters shown as `\xNN`, and the first one found (today `text.*`).
- `link_count_max` and `link_shortest`: for the comptime bound in `commands.zig`.

Nothing else is public; `html.zig`'s reader stays inside the library.

**Root build**: `build.zig` makes the `md` module with `b.createModule` from `lib/md/src/root.zig` (by path, not a package dependency) and imports it into `teams` and the release module; `teams` code uses `@import("md")`. The root `test` step also runs the `md` tests, so `zig build test` runs the same 222 tests before and after. The root `build.zig.zon` keeps `.dependencies = .{}` and adds `lib` to `.paths`.

**Chunks** (each committed once `zig build test` passes):

1. **0.12.0**: `build.zig.zon` to 0.12.0 (its own chunk), then the PLAN section and CHANGELOG entry renamed to 0.12.0.
2. **`lib/md` skeleton**: `build.zig`, `build.zig.zon`, an empty `src/root.zig`; `cd lib/md && zig build test` passes.
3. **The move**: `git mv` the four files; `root.zig` re-exports the interface; the root `build.zig` wires `md`; `Message.zig` and `commands.zig` use `md.*`; `src/chat/root.zig` drops the four. No line of the moved code changes but its imports. Check: 222 tests before and after, and the built binary's `messages`/`send` output on the test fixtures unchanged.
4. **README**: one line under "Build from source" that `lib/md` holds the Markdown code and `cd lib/md && zig build test` tests it.
5. **Gate**: the three reviews of the moved code, until a round finds nothing new (fake-link stop rule as before for `messages`).

**The owner's answers** (2026-11-24): (1) the new names, `writeMarkdownAsHtml` and `writeHtmlAsMarkdown`; (2) add the seeded round-trip test as its own chunk after the move.

**Questions put to the owner:**

1. The interface names `writeMarkdownAsHtml` / `writeHtmlAsMarkdown` (recommended), or keep today's file-level names `teams_html.writeMarkdown` / `markdown.writeHtml` through `md.teams_html` and `md.markdown`? Recommended: the new names, since `markdown.writeHtml` reads backwards (it writes Markdown). The files keep their names, so the move changes no code inside them.
2. Fuzz tests: add one deterministic randomized round-trip test to `lib/md` (seeded PRNG, about 10,000 random links through both conversions, expecting the same target), or none? Recommended: add it as a chunk after the move, so the move itself changes no tests.
- **Done** (2026-11-24): `b6620f6` version 0.12.0; `9135104` PLAN and CHANGELOG renamed; `746d948` the `lib/md` skeleton; `2e4a173` the move (the four files move unchanged: `git` shows them as pure renames; tests 222 before, 223 after, the same tests plus `md`'s root test block; `cd lib/md && zig build test` runs 78); `9340cc3` the README line; then `4d0cfb0` the seeded round-trip test: 10,000 random links (letters, digits, a space and every Markdown and HTML special byte, in text and address) through `messages`' conversion and back through `send`'s inline writer (`writeInline`, what `writeMarkdownAsHtml` uses for each line), expecting the same address and one link; the full suite is then 224. A mutation (dropping `>` from the target escapes) makes it fail.

- **Round 18** (the same three reviews of the moved code, `48d164a..c25e433`). mr-review checked the four files are byte-identical renames, that nothing outside `lib/md` reaches into it and it imports nothing outside itself, and that `zig build release` works from a copy holding only the `.paths` files.
  - STYLE 1.3: `lib/md/src/root.zig`'s test block is the standard `refAllDecls` (still 79 tests). STYLE 6.5: the round-trip test writes into stack buffers, sized in a comment, and reuses the start of its input for the expected link.
  - Tiger Style: no compound conditions and asserted promises in `roundTripPiece`; blank lines around each buffer; `addMd` and `lib/md/build.zig` pass every module option, as the release module does; `addExe` takes its two modules as an `ExeImports` struct; `commands.zig` calls `md.writeVisible` with no alias; the byte-set comment says digits, a space, and why there is no tab.
  - mr-review: `md.Control` is no longer public (the plan lists six names; nothing used it); the CHANGELOG has an entry for the move; this record names the test's path and hash.
- **Round 19** (the same three reviews of `1afdf1b`). mr-review checked the stack buffers against the worst case (177 bytes of HTML), that `refAllDecls` reaches all 79 library tests, and that every option value spelled out equals Zig 0.17.1's default.
  - STYLE 4.5 / Tiger Style: `roundTripPiece` also asserts no two spaces together. STYLE 5.1: the release `addExe` call passes its imports inline, like the dev one.
  - Tiger Style: the round-trip buffers are sized from `round_trip_html_size_max`, with a comptime assert built from the named constants; a `u32` length. Every build call spells out its options: one `moduleOptions` for every module (the dev `teams` module too), `addTestRun` for every test step (and the same in `lib/md/build.zig`), and `addExe`'s `addExecutable`.
- **Round 20** (the same three reviews of `fe7253c`). mr-review: every spelled-out value equals Zig 0.17.1's default; `zig build --help` and the `--verbose` compile lines are the same before and after; passing `md` through `.imports` is the same as `addImport`.
  - STYLE 2.3: `moduleOptions` is `ModuleWanted.options`, a method on the struct it reads.
  - Tiger Style and mr-review (naming, comments): the comptime block's locals are `escaped_size_max` and `html_size_max`, one qualifier for one quantity; the constant's doc says it is room for the longest HTML (177 bytes), and the in-test comment gives the worst cases (72 and 177 bytes). Not changed: `ModuleWanted` and `CreateOptions` passed by value (the copy is the point, and `createModule` takes `CreateOptions` by value).
- **Round 21** (the same three reviews of `d97c7a2`): STYLE and mr-review found nothing new (mr-review: compile lines unchanged; the worst cases measured 177, 72 and 177 bytes, as the comments say). Tiger Style: the buffer room is `round_trip_html_buffer_size`, so the comptime assert reads worst case (`html_size_max`) against room, not one "max" against another.
- **Round 22** (the same three reviews of `cb1e238`): no new findings from mr-review, STYLE or Tiger Style. **Gate passed.** 0.12.0 waits for the owner's go-ahead to push and release.
- **After the gate** (2026-11-25, the owner's request before release): the MCP `send` tool's description lists the Markdown `send` supports, each form checked against `send`'s code and tests (bold, italic as `_` or `*`, strike, code, code blocks, `https` links, `#`–`###` headings, `-` and `1.` lists, `>` quotes); says HTML shows as literal text; and keeps its rules. The `text` field says "Markdown (CommonMark)", the size still from `send_text_size_max`. The `tools/list` test and the CHANGELOG follow. One gate round follows.
  - Gate round on it: STYLE and Tiger Style found nothing. mr-review checked each listed form works, HTML shows as literal text, and the live `tools/list` answer is valid JSON matching the test. To the owner: "Markdown (CommonMark)" promises more than `send` reads (autolinks, nested lists, `---`, images and `####` show as typed; a single newline is a line break; strike is a GFM extension), so an agent may send those.
  - The owner chose option 1: the description says "Markdown", adds "The tool formats nothing else; it shows as typed." after the Supported list, and the `text` field says "The message in Markdown (see the tool for what is formatted), at most 16 KiB of UTF-8." The CHANGELOG line and the `tools/list` test follow. One gate round follows.
  - Gate round on option 1: STYLE and Tiger Style found nothing; mr-review found "The tool formats nothing else" untrue (`*`/`+` lists, `1)` items, `>` without a space, `http` links and titles, the fence's language word, `\` escapes). The owner chose to keep the sentence and complete the Supported list. Checked against the converter again, which added one more: a new line is a line break and a blank line is kept. The CHANGELOG line and the `tools/list` test follow. One gate round follows.
  - The owner chose, before release, to fix two `send` bugs the description round found, so `send` reads them as CommonMark does (approved in the comms chat on 30/11/2026, no separate plan): (1) a `\` before a backtick is read before fences, so `\``` ` opens no code block; (2) `__text__` is bold, with the `_` rules (`snake_case` stays). Images stay `!` and a link (decided: simpler, and the link still opens the image). Then the description lists the rest: `__bold__`, images, numbered lists numbered from 1, the one language word, headings need a space, blank lines, `<…>` targets.
  - Gate round 1 on the fixes (`e9ca245..5d171f8`): STYLE and Tiger Style found nothing (two fence doc comments not exact). mr-review: a run of 4+ `_` lost its text, and `_foo__` was a regression from the `__` commit; fixed in `cb885e9` (the whole run decides; a failed `**`/`__` tried as italic, with the rule of 3). The description says a fence opens anywhere on a line and an unclosed block runs to the end, and images need a web address; the doc comments are exact. Deferred as known limits, listed in the CHANGELOG (owner accepted): a fence language word with a backtick, `**a __b__ c**`, and `messages` not escaping `*`, `_` and backticks in text.
  - Gate round 2 (`5d171f8..809b33f`): STYLE found nothing. Tiger: the bold-to-italic retry is `nextMarkerBoldAsItalic` with guards, which writes a failed `**`/`__`'s first byte as text (spec 444, 454); `markerRun` in one call; one doc comment exact. mr-review: blocker, `cb885e9` made a long marker run cubic (16 KiB of `*` about 8 minutes); a run that can't close is skipped whole, and a run with nothing to close and no partner is text in one pass (`nextMarkerRunText`, `markerCloserFind`); 16 KiB worst lines at most 0.16 s ReleaseSafe, with a test. `**call __init__ now**` stays as typed again, as the accepted limit says. CHANGELOG: a Fixed line for runs lost since 0.11.0; the description says exactly where a fence ends. Spec emphasis, 112 one-line examples: 78 match (65 before this work), none worse. Accepted known limits: `` ````a``` `` drops its text as the language word; a fence takes priority over inline code.
  - Gate round 3 (`809b33f..b0b1328`): STYLE found nothing. Tiger: asserts in the run helper, a positive closer check, a call-history name (a lone `~` is no marker, so the null check stays). mr-review: snake_case became quadratic (a run that can't open now never searches); and `cb885e9` paired markers CommonMark's rule of 3 forbids (`see **foo*bar`), a regression against v0.11.0. The owner chose the rule of 3 for closers too. Decided: replace the opener-driven marker code with CommonMark's own "process emphasis" (`lib/md/src/emphasis.zig`): runs are read first (escapes and code hold none; each link's text is paired apart), then each closer takes the nearest opener it may, so pairs nest and bold can hold bold; `~~` as pandoc reads it (no space on the side it marks, two `~` a pair, the rule of 3). Checked against pandoc `commonmark+strikeout`: 111 of 112 one-line spec emphasis examples (79 before; the one left is a no-break space); on 80,000 random lines, none that v0.11.0 or `b0b1328` got right is wrong now. Worst 16 KiB lines: 0.00 s. New known limit: past 1,024 runs on a line, the rest are text.
  - Gate round 4 (`b0b1328..a6b7b76`). STYLE: the file is `Emphasis.zig`, a type; `?u32` in place of the `none` sentinel; call-history names. Tiger: bounded list loops; asserts (comptime limits, arguments, `offset`); nested ifs for compound conditions; `*const Run`; `Span` and `OpenerSearch` in place of same-type argument pairs; `run_count`/`pair_count`; byte names apart from run names; test literals named; `codeEnd`, as links and emphasis both call it. mr-review: a `~~~` closer left with one `~` blocked later strike closers (fixed: one `~` left is spent); tests for link-text chains (spec 473, 474), the pair limit and pandoc's `~~`; exact counts in the CHANGELOG. The owner: runs of three or more `~` that differ from pandoc are a known limit; `messages` joins two of the same bold, italic or strike side by side (`**ab**`), and a mark ending after punctuation before a letter is a known limit. Round trip of 30,000 random b/i/s lines: see round 5.
  - Gate round 5 (`a6b7b76..13654c4`). STYLE found nothing. Tiger: `Emphasis.zig` ordered fields, types, then methods; opener and closer runs named alike. mr-review: the `messages` join looked one tag ahead, so nested marks (`<b><i>a</i></b><b><i>b</i></b>`) and marks with tags between them still showed `**a****b**`; now bold, italic and strike closers wait for what comes next, and the same mark opening before any text, space, line break or other mark goes on (a space from inside the first mark may stay inside). The known limit covers a mark that starts or ends at punctuation with a letter outside. Round trips of 30,000 random b/i/s lines, and 30,000 with underline, spans and line breaks: none that `13654c4` got right is wrong; every line v0.11.0 got right and this gets wrong has `*`, `_` or `~` in its text (the `messages` escaping limit) or a mark starting or ending at punctuation beside a letter.
  - Gate round 6 (`13654c4..2fbdacf`). STYLE found nothing. Tiger: `tagMarkOpenGoesOn` only checks, and `tagMarkOpen` changes the state; asserts on waiting closers; `closers_pending`, `Closer`, `writeClosers`; `expectMarkdownRoundTrip`; opener and closer names alike in `Emphasis.zig`. mr-review: a dead line-break check is an assert; the dropped `<b>ab</b>` round-trip test is back; on misnested HTML a mark that closes early first closes the marks inside it (`<b><i>a</b>c</i>` → `**_a_**_c_`). The owner chose: italic is written `*` when a word is right outside it (`*a*b`), else `_`; a look-ahead finds the word after the italic's closing tag, past tags of marks that go on. Round trips: 30,000 b/i/s lines right in v0.11.0 / `2fbdacf` / now: 3,648 / 3,636 / 3,810; 30,000 with u, span, br: 4,563 / 4,669 / 4,836; none that `2fbdacf` got right is wrong.
  - The owner set the 0.12.0 goal: fully conformant Markdown with this project's own parser, no third-party library (`cmark-gfm` declined). A conformance plan follows round 6.
  - Gate round 7 (`2fbdacf..b559834`: round 6, A0, A1–A5). mr-review: a blocker, a valid 8 KiB message (`'-\n*\n'` × 2049) crashed `send`: `room` reserved one container where a list item may open two; `Room` now counts openings and frames per kind (`.item` reserves a list and an item), so `block_count + frame_count + 1` never passes the limit (asserted), with a test at the limit's edge for both parities. The `messages` italic look-ahead was quadratic across `<br>` (1.65 s at 120 KiB); it stops at a line's end (`tagEndsLine`), with a test. Indented code drops last lines of only spaces. STYLE: `List.start: ?u32` (null for bullets) in place of `ordered`; `ListMarker` holds only its byte; `Scan.blank()` and `indentColumns()` as functions; no `offset` default; call-history names (`readLineStart…`, `startItemMarker`, `nextCodeWrite`, `MarkdownBlocks`); `catch unreachable` with its reason; the spec test imported from `teams_html.zig`. Tiger: fields, types, methods in order; nested ifs; `HeadingAtxStart`, `FenceStart`, `Span`; bounded loops; `u32`; asserts; `frame_count_max`; `addChild` takes the finished kind; byte and column names (`advanceBytes`, `advanceColumns`, `indent_columns`, `line_number`); size asserts and the stack sketch; `MarkdownBlocks` in short methods; `link_policy` everywhere; explicit JSON parse options. Spec list: 344, 475–477 to raw HTML; 346, 480, 481 to autolinks; 353, 354 to a known limit. Decided: D3 also between blocks in a quote or list item (not between items); the MCP `send` description and CHANGELOG describe the new block rules. The A1–A5 merge and the A6 move were in the report the owner answered with "go".
  - Gate round 8 (`b559834..5bb57ef`). STYLE: no default for `Blocks.text`, `Scan.next_nonspace` and `next_nonspace_column` (each is set where it's built). Tiger: `line_blank` at its use; an assert in place of a clamp in `addLine`; `u32` run lengths; `byteAt` stated positively; the option types before `@This()`; `MarkdownBlocks` reads `blocks.text`, no copy; closing marks assert the container on top; heading content bounds asserted; `tagMarkOpenItalicWordAfterLineEnd`. mr-review: the italic look-ahead stopped at `<hr>`, which `messages` writes nothing for, and at a code block inside a link, which is text: `<i>a</i><hr>b` lost its italic (`_a_b`); the line ends now match `Output.tagOpen`/`tagClose`, with the link state passed in. Indented code also drops last lines of only tabs. The `send` description and CHANGELOG say a backtick run with another backtick on its line is inline code, indented code needs a blank line after text, and a blank line between list items spaces them out instead of being kept.
  - Gate round 9 (`5bb57ef..9da7119`). STYLE found nothing. Tiger: one test comment said spaces only. mr-review: the italic look-ahead still disagreed with `messages` where it writes nothing or text: `<h4>`–`<h6>`, a stray `</br>` or `</pre>`, inline code inside a link, a mark already open; and it took an emoji as nothing. It now follows each tag as `messages` writes it (`tagMarkOpenItalicWordAfterTag`): line ends only where `Output.tagOpen`/`tagClose` end a line (`headingLevel`, opening `<br>` and `<pre>` outside a link), a link's or code's marker as punctuation, an emoji as its `alt` text, a mark still open as nothing; and it reads at most 64 tokens after the italic closes, which also bounds a long line of linked italics (5.2 s at 480 KB before). The send description and CHANGELOG say a backtick run with another backtick on its line is no fence and its backticks are read in the line. Round trips: no line the last commit got right is wrong.
  - Gate round 10 (`9da7119..9bdb612`). STYLE: the look-ahead's argument bundle should own its state. Tiger: a duplicated `in_link`, a leaf that changed its caller's state, overloaded names, missing asserts, a test with no stated goal, a short description line. mr-review: the look-ahead still guessed wrong where a tag writes nothing (a closing tag for a mark not open, an empty mark, a mark that closed inside the italic, an italic tag inside the italic) and went quadratic on nested italic tags (7.9 s at 240 KB); and its 64-token cap lost italics past it. Decided: no look-ahead. `writeHtml` writes twice: the first pass writes nowhere (`ItalicProbe`, a writer with no buffer) and notes, for each italic, whether a word byte is right before its opener or right after its closer; the second writes `*` for those. Both passes write the same bytes but for those markers, so the first sees exactly what the second writes; it is linear and has no cases to keep in step with `Output`. Past 4,096 italics, an italic is `_`. Tests for each of the reviewer's cases and for nested italic tags at size. The Tiger and STYLE items on the look-ahead went with it; the description lines are reflowed.
  - Gate round 11 (`9bdb612..088553a`). STYLE: `ItalicProbe` keeps its own notes (`opened`, `closed`, `star`, each owning the 4,096 limit). Tiger: `drain` wrapped to 100 columns; asserts (`drainFirstByte`'s data, no closer waiting after the probe's write, both passes met the same italics); `italic_count_max`'s reason; a test across the limit (4,096 noted, the next `_`); a goal comment on the nested-italic test; `Italics.noted` in place of an overloaded `written`; the description's Supported list reflowed to the width (`tools/list` byte for byte the same).
  - mr-review on round 10: an italic right after an emoji lost its italic (`x_a_ b`), as the opener read a hand-kept `word_before`, which `tagOpenImage` never set. `word_before` is gone: `ItalicProbe` keeps the last byte it drained, and an opener reads it, so both sides of an italic read the bytes really written (one source of truth). The 4,096 limit counts italic openers, as an italic across line ends opens on each line; the doc and CHANGELOG say so, and the CHANGELOG lists it and the bold-then-italic `***` run as known limits.
  - Gate round 12 (`088553a..c255b7a`). STYLE found nothing. mr-review: PASS; 163,000 fuzzed messages showed every italic marker read from the bytes written, no crash; a nit: the description's reflow split the code span "`> `" across two source lines (fixed; `tools/list` byte for byte the same). Tiger: the limit checks stated positively; `noteOpener` and `noteCloser` named as verbs.
  - Gate round 13 (`c255b7a..1816721`). mr-review: PASS (no behaviour change; `tools/list` byte for byte the same). Tiger found nothing. STYLE 5.4: `noteOpener` nested its body under the positive limit check; it is flat now, with guard clauses before the positive check.
  - Gate round 14 (`1816721..6ffd8d6`): no new findings from mr-review, STYLE or Tiger Style. **Phase A's gate passed** (A0–A5, D14, and the `messages` fixes made on the way). Phase B next.
- B1 (2026-11-30): `lib/md/src/entities.zig` reads `&name;` from WHATWG's `entities.json` (checked in with a CC BY 4.0 notice in `spec/NOTICE`, as the owner chose; built into a sorted table at compile time, names kept with their `;` so the file's order is sorted), and `&#123;`/`&#x7B;` (0, past U+10FFFF or a surrogate as U+FFFD). Text and link addresses decode them. Link addresses are now written as CommonMark's renderer writes them: escapes and references decoded, every byte outside the safe set percent-encoded (`%20`, `%C3%B6`); the link tests and the random round-trip test expect that. Spec 39 is listed as a test artefact: `send` writes the spec's HTML exactly, but the test's D2 rewrite reads `&#10;`'s line break as a soft break. Spec: 465 of 652.
- B3 (2026-11-30): autolinks, `<scheme:…>` and `<name@example.com>`, as CommonMark reads them (no `\` escapes inside; references decode); both scanners (links, emphasis) skip them as a unit, as code spans. `send` links web and `mailto:` ones (D7, also for `[text](mailto:…)`); others stay text. Tests that used `mailto:` as an unsent scheme use `ftp:`; tests where a broken link's `<https://…>` now reads as an autolink expect that. All autolink examples match; 526 too.
- B4a (2026-11-30): a link's title is written as its `title` attribute, decoded and escaped. Spec: 487 of 652.
- B5 (2026-11-30): an image is sent as a link to it, its alt text the link text, written plain (D5). An image may hold links and images, and a link an image (a badge sends one link, to the outer address). Links are listed in the order they start, an inner one after the one holding it; `Inline` writes from the whole line up to an end; emphasis pairs per link text with an explicit stack, not recursion. Decided: an image with no alt text stays text, as an empty link does (581 and the empty links 484 and 487 are listed as `limit_empty_text`). Spec: 495.
- B4b (2026-11-30): the spaces around a link's address and title may hold one line break (510). 491, 494, 524 and 536 are relabelled raw HTML (D6). Spec: 496.
- A6a (2026-11-30): the parts of a link (escape, spaces, address, title) move to `link_syntax.zig`, shared with definitions. No change in behaviour.
- A6b (2026-11-30): `link_syntax.definitionAt` reads a definition. A paragraph's leading definition lines write nothing; a paragraph of only definitions is no block, and a blank line before it counts for the next block (D3). A setext underline under only definitions is no heading's; under definitions and text, the definitions stay a paragraph before the heading. Spec: 506.
- B4c (2026-11-30): `References.zig` collects the definitions (first of a label wins); full, collapsed and shortcut reference links. Decided: `link_shortest` is now `[x]` (3 bytes), so `link_count_max` is `text_size_max / 3 + 1` (5,462, about 260 KiB of stack), and every link in a 16 KiB message is still found. 196 is listed as a test artefact (a title's line breaks, rewritten by the test's D2 step), 201 as raw HTML. Spec: 569.
- **The owner's answer on case folding** (2026-11-30, via comms, option 1): labels match by Unicode full case folding. Unicode's `CaseFolding.txt` (18.0.0) is checked in under `spec/` with the Unicode License v3 notice in `spec/NOTICE`; `case_fold.zig` builds the C and F mappings into a table at compile time, as `entities.zig` does. A folding is at most 3 times its character's length in UTF-8 (asserted at compile time), so label buffers are 3 times the size. Spec: 571.
- **The owner's answer on Unicode flanking** (2026-11-30, via comms, option 1): `*`, `_` and `~` decide if they open or close by Unicode whitespace (Zs) and Unicode punctuation and symbols (P, S), as CommonMark does. Unicode's `DerivedGeneralCategory.txt` (18.0.0) is checked in under `spec/`, under the Unicode License v3 notice already in `spec/NOTICE`, and built into a range table at compile time.
- B6 (2026-11-30): the 72 raw HTML examples are relabelled deliberate D6 (each has a raw tag in its Markdown); 484, 487 and 581 deliberate D15.
- B8 (2026-11-30, 3632c14): emphasis flanks by Unicode whitespace (Zs) and punctuation (P, S), from the checked-in DerivedGeneralCategory.txt, read section by section to keep the compile fast. Spec: 573 of 652; the other 79 are deliberate (D6 72, D14 2, D15 3) or test artefacts (2).
- **Phase B gate, round 1** (2026-12-01, on `42115d9..3632c14`):
  - STYLE (applied): `catch unreachable` comments (4.3) in References, case_fold, char_class, entities; dead branches in `entities.referenceAt` removed (5.2); `Autolink.kept` a method (2.3); `References.find` a method, `LinkContext` holds `?*const References` (2.3); the dead `limit_unicode_flanking` reason removed (5.3); `definitionAt`'s title read flat in `definitionAtTitle` (5.4).
  - Tiger Style (applied): compound conditions split and `else if` chains made trees; the link test split under 70 lines; `Link` and `LinkContext` passed by `*const`; `@divFloor`; `u32` for counts; `label_size_max` from `link_syntax.label_len_max`, and `name_len_max` asserted against the entities; asserts added (definition progress, emphasis depth, reference brackets, href and title lengths, `definitionAtLineEnd`); variables moved to where they are used; `link_syntax.DefinitionSpans` and `TextSpan.slice` so no name means two things; helpers named for their callers (`nextLinkInside`, `nextLinkWriteDecoded`, `rangesParseSection`, `referenceAtNumericSent`, `definitionAtLineEnd`, `writeWantedImageAttribute`), `addressAllowed` neutral; public functions first and `@This()` after the types; binary searches through `std.sort.binarySearch`; `digits_end`; `until` for the section parameter; the `escapeLen` and `TextSpan` aliases removed.
  - mr-review, the owner's answers (via comms, option 1 each): G1, a message of only link reference definitions crashed `send` and the MCP server (an assert on empty HTML); `send` now refuses it with `SendShowsNothing` before any chat lookup. G2, a label of stray UTF-8 continuation bytes passed `labelEnd` and tripped an assert; `labelEnd` now counts each byte that starts no valid character as one (`link_syntax.charLen`, shared with folding and `char_class`). G3, a numeric reference to a control character but tab and line feed (C0, DEL, U+0080 to U+009F) decodes to U+FFFD, so D9 can't be bypassed. G4, an escape counts as two label characters, as in CommonMark.
  - Parked for the milestone report: mr-review's nit that `Blocks.zig`'s "about 0.5 MiB" counts only `Blocks` (about 1.1 MiB in all with `References`, `Emphasis` and the link buffer, on the 8 MiB main thread).
- **Phase B gate, round 2** (2026-12-01, on `3632c14..887f780`):
  - STYLE (applied): `LinkContext.references` is no longer optional, as only tests had none (3.2); tests use `context_web` with an empty `References`. A `catch unreachable` comment names its invariant (4.3).
  - Tiger Style (applied): `tags_dropped` declared in the branch that uses it; `Autolink.kept` and the blank and anchor flags set by nested `if`s, not `or`.
  - mr-review: round 1's shared character count decoded a stray byte 0xA0–0xFF as a Latin-1 character (std's `utf8Decode` doesn't check a 1-byte slice), so `*\xA0a*` lost its italic and a `[\xDF]` label matched `[ss]`. Decided (restores what G2 approved): `link_syntax.charAt` gives no code point for a byte that starts no valid character, which is other beside a run and folds to itself. Tests pin both. G5 (a definition alone in a quote or list item sends an empty container), decided via comms, option 1 (the operator can change it): kept, as CommonMark writes the same HTML; `runSend`'s comment now says it refuses text that writes no HTML. Nit, no change: `rangesParse`'s sort now also shifts equal lows, which can't occur in disjoint ranges.
- **Phase B gate, round 3** (2026-12-01, on `887f780..f08d6c3` and the G5 comment): STYLE and Tiger Style found nothing; mr-review passed with one nit. G6, decided via comms, option 1 (the operator can change it): `text.zig`'s `nextControlCharacterLen` and `link_syntax.charAt` both read a UTF-8 character's length; `Char` and `charAt` move to `utf8.zig`, which `text.zig`, `link_syntax`, `char_class` and `References` use, so one rule reads a character (round 2's regression came from a split rule like this). `utf8.zig` has its own test.
- **Phase B gate, round 4** (2026-12-01, on `f08d6c3..fde4da5`): STYLE found nothing. Tiger Style (applied): `charAt` asserts its result, `1 <= len <= text.len`, which every caller relies on. mr-review passed: the old and new character rules agree on every input of up to 4 bytes (4,311,810,304 checked). Its two nits, decided via comms, option 1 each: G7, `utf8.zig`'s test pins F4 90 80 80, an F5 start and the 3- and 4-byte overlong forms, and a `writeVisible` test shows the C1 bytes inside `F4 90 9B 80` escaped (D9 relies on `charAt` rejecting them); G8, the `runSend` test is named for what the code refuses, text that writes no HTML (G5); `SendShowsNothing` stays.
- **Phase B gate, round 5** (2026-12-01, on `fde4da5..387bc1c`): no new findings from mr-review, STYLE or Tiger Style. **Phase B's gate passed** (B1–B8, A6, case folding, Unicode flanking, and the gate's own fixes G1–G8). `send` matches 573 of the spec's 652 examples; the other 79 are the owner's deliberate differences (D6 72, D14 2, D15 3) or test artefacts (2). Phase C next.
- **Phase C plan** (2026-12-01; C1–C5 approved with the conformance plan, C6–C10 approved by the owner via comms, "Approve all"). Measure: a test takes `send`'s HTML of each spec example, shows it with `messages`, sends that again, and compares the two HTMLs without D3's blank-line spacers. 172 of 652 differ at the start; each is listed by its chunk.
  - C0 the read-back test and its list. C1 escape text CommonMark would read as markup (`\`, `*`, `_`, `` ` ``, `[`, `<`, `&` before a reference, `#` that starts a line or ends a heading; a longer backtick run or fence around code that holds one). C2 `<hr>` as `---` after a blank line. C3 a loose list keeps a blank line between items. C4 link titles. C5 `<h4>`–`<h6>`. C6 an ordered list's start number; lists side by side stay apart. C7 blocks in a list item indented to it. C8 a line break in an h1 or h2 in setext form; emphasis across a line break written once. C9 empty items, quotes, headings and code shown; code lines of only spaces kept. C10 emphasis crossing emphasis or a link.
- D16 (answered 2026-12-01, via comms, option 1) `messages` collapses runs of spaces, tabs and spaces in code as Teams renders the HTML, so it shows what the reader sees; 12 read-back examples are listed as deliberate.
- The owner's answers on the read-back (2026-12-01, via comms, option 1 each): marks of one kind nested in each other stay joined, as the earlier "join marks" answer has it (16 examples deliberate at first, 19 after C8 and C10); code inside a link stays plain text, as the earlier link-spoofing answer has it (2 deliberate). Example 39 is a test artefact.
- Phase C chunks (2026-12-01), each after a full run: C0 8cf7e79; C2 5d81075 (decided: a rule is `***`, not `---`, which right under text underlines it, and whose blank line would loosen a tight list); C4 690a22c; C5 6309fba; C3 c1989dd; C1 5ec14cd (escapes only where CommonMark would read markup, so `snake_case`, `C:\path`, "a < b" and "Tom & Jerry" stay as typed); C6 df85c12; C7 86410f0 (one container stack for the line prefix; after a quote, a blank line only before text); C10 afa3885 (a nested mark's close is ignored, as its open was); C8 dd26124 (emphasis open across `<br>`; h1 and h2 with a `<br>` underlined; h3–h6 keep the split, a known limit); C9 (empty headings, quotes and items shown; `send` keeps a code block's blank first and last lines with one more line break, as HTML hides them, and the spec test's normaliser does the same). Decided: example 138 (`<code> </code>`) is deliberate, as `messages` leaves out markup around nothing, as before. The read-back list now holds only deliberate examples (D16 12, joined marks 19, code in links 2, empty markup 1) and one test artefact.
- **Phase C gate, round 1** (2026-12-01, on `3164b1f..485478e`):
  - STYLE (applied): one `Heading` union for the open heading (3.4, 3.1); a `Next` union, with `markup` for an unknown neighbour, not a raw 0 (3.5).
  - Tiger Style (applied): compound conditions in helpers (`textEscapesUnderscore`, `textEscapesBackslash`, `textEscapesTilde`, `textEscapesHash`, `tagOpenHeading`, `tagOpenListMarkerOther`); no alias in `tagOpenList`; caller-prefixed names (`tagOpenListStart`), `empty_last`; no double negation in `textWord`; capture names; asserts in `textEscapes`, `tagCloseQuote`, `writeWanted`, `tagMarkClose`, `writeBlankLinePrefix`; `listStart`'s dead empty check gone.
  - mr-review, the owner's answers via comms (option 1 each): G9, a line's start after a `<br>` inside a mark or link is escaped again (`startsLine` counts written markers as written); G10, an underlined heading gets a blank line before it, unless first or an item's first line; G11, `~`, `&` and `!` beside unknown markup are escaped, as is a `~` at a strike's edge; G12, an empty underlined heading falls back to `#`, a blank line in one only ends the line, and its end is its own `</h1` or `</h2`; G13, list numbers past nine digits go on from the item count; G14, a paragraph after a quote in a list item loosens the list, a known limit; G15, `send`'s extra line break for a code block's blank first or last line is approved as part of C9. Stale CHANGELOG limits are corrected.
- **Phase C gate, round 2** (2026-12-01, on `485478e..60c7f97`):
  - STYLE (applied): `TextAround.previous` has no default, and images pass what is before them (3.6); a `ListKind` union, `bullet` or `ordered` with its start, not a flag beside a dummy 1 (3.1, 3.4); the heading's blank-line choice a guard-clause method, `tagOpenHeadingSpacing` (5.4); `tagOpenHeading` a method (2.3).
  - Tiger Style (applied): one `textPrevious` helper, not two `or`s; no `next` alias; heading levels asserted where made and used; `Next` renamed `Neighbour`, `.markup` renamed `.unknown`, as it means markup, nothing or text not known here.
  - mr-review: three gaps in round 1's fixes, decided by the agent as they restore what was approved, each with a test: G9's check for waiting closers skipped the line-start escape after `<b>a<br></b>- x` (removed: `flush` writes waiting closers on the line before); G11 now reaches emoji alt text; G10's blank line isn't written inside an open link. The owner's answers via comms (option 1 each): G16, an underlined heading after text in a list item loosens the list, a known limit beside G14; G17, an empty block inside an underlined heading splits it (hand-made HTML only), a known limit; G18, an emoji's alt text at a line's start is escaped as a block marker, as typed text is (older than phase C), with a test.
- **Phase C gate, round 3** (2026-12-01, on `60c7f97..dc7adde`):
  - STYLE (applied): no `ImageAltStart` middleman (5.1).
  - Tiger Style (applied): `TextAround` moved into `Output`'s types; `Neighbour`'s methods take `neighbour`; image values worked out where they are used; an assert that alt text isn't empty.
  - mr-review, decided by the agent as they restore approved behaviour, each with a test: a crash from C8, `<p><b>a<br></b><b>x</b></p>` failed an assert in `tagMarkOpenGoesOn` (a panic in ReleaseSafe), now a guard, so a mark closed after a line break doesn't join one opened after it; G18's gap, an emoji's alt text that starts with a space or holds a raw line break wasn't escaped, now written through the same word loop as typed text (`textRun`). G19, decided via comms (option 1): an underlined heading inside a link with text after it breaks the link (display only, hand-made HTML); `===` joins the existing known limit for text after a line break inside a link.
- **Phase C gate, round 4** (2026-12-01, on `dc7adde..a3f9356`): mr-review passed, with nothing new; it checked the `tagMarkOpenGoesOn` guard on every path and ran 200,000 random emoji alt texts against typed text and 400,000 random messages for panics, with no difference and no panic. STYLE (applied): the dead empty-alt check removed (5.2), the emoji branch a guard with no `else` (5.4). Tiger Style (applied): `wroteText` only on the `[image]` path; `next_last`, qualifier last. Also in this commit, the owner's D4 answer: `send` writes `#####` and `######` as `<h4>`. Then G20, from that round's mr-review, decided via comms (option 1): a number alone at a line's start whose `.` or `)` comes after a tag (`1<span></span>. x`, or an emoji's alt) read back as a numbered item; the `.` or `)` is now escaped (`line_number_pending`), with tests; `&gt;` at a line's start uses the same rule (`textEscapeLineStart`).
- **Phase C gate, round 5** (2026-12-01, on `a3f9356..02276d6`): STYLE found nothing. Tiger Style (applied): a compile-time check that `heading_level_max` is 1 to 5, and asserts that a heading's level is 1 to 6 where it is written. mr-review: the CHANGELOG's spec count was stale after D4 (571 of 652 match; 81 deliberate or test artefacts), corrected. G20 (above) is in this commit too, so round 6 reviews it.
- **Phase C gate, round 6** (2026-12-01, on `02276d6..15af123`): STYLE (applied): `word.len > 0` asserted in `textEscapeLineStart` and `textNumberWord`, not handled as a value (4.5). Tiger Style (applied): the G20 flag cleared where a line ends, with a paired assert and a regression test; the nine-digit limit one constant, `list_number_digits_max`, tied to `list_number_max` at compile time. mr-review, decided by the agent as it restores what G20 approved: the flag lived too long and was set too narrowly, so code right after a number showed a stray `\` (``1`\. x` ``), a number in several pieces still made an item (`1<span></span>2<span></span>. x`), and a space, a marker or a link's end between still drew a `\`. Now `line_number_len` counts the number's digits so far; `lineNumberBefore` gives them only if nothing (no space, marker, waiting closer or link end) comes between; `textEscapeLineStart` escapes the `.` or `)` that ends a digits word continuing it. Tests for each case.
- **Phase C gate, round 7** (2026-12-01, on `15af123..4d0d57e`): mr-review found no bug (1.5 million random inputs: no numbered item, no needless `\.`, no panic); it asked for tests of the nine-digit limit across pieces (added) and two doc fixes (done). STYLE (applied): one numbered-item check, as `textEscapeLineStartMarker` keeps only the other markers and `textEscapeLineStart` reads numbers at a line's start and after a tag alike, with no `starts_line` parameter beside `number_before` (5.2); the digit bound asserted (4.5). Tiger Style (applied): the stale doc line removed; `line_number_digit_count`, `digit_count_before`, `textRunNumberDigitCount`, not `len`; the bound and the line-start link asserted; `list_number_max` asserted to fit a u32.
- **Phase C gate, round 8** (2026-12-01, on `4d0d57e..81bbb0c`): STYLE found nothing. mr-review passed (1,000,000 random messages through the old and new code: no difference, no panic); its one finding, a doc reference to the removed `textEscapeIndex`, is corrected. Tiger Style (applied): the same doc fix; the digit bound asserted on each function's argument; one name, `digit_count_before`, for the optional count.
- **Phase C gate, round 9** (2026-12-01, on `81bbb0c..8eb9b55`): mr-review passed and STYLE found nothing. Tiger Style (applied): the unwrapped count keeps its unit, `digits_before`, not `count_before`.
- **Phase C gate, round 10** (2026-12-01, on `8eb9b55..5c1385b`): no new findings from mr-review, STYLE or Tiger Style. **Phase C's gate passed.** 0.12.0's conformance work is done: `send` matches 571 of the CommonMark spec's 652 examples, the other 81 being the owner's deliberate differences (D4 2, D6 72, D14 2, D15 3) or test artefacts (2); `messages` shows `send`'s HTML of every example as Markdown that `send` reads back the same, but for 35 deliberate examples (D16 12, joined marks 19, code in links 2, empty markup 1) and 1 test artefact.

## 0.12.0 release

Released 2026-12-01 by the comms agent, on the owner's go-ahead to it. `main` pushed `ffe1d9d..777dfd3`; 777dfd3 is a README commit, the download steps naming 0.12.0, made after a full `zig build test`. Tag `v0.12.0` pushed. The GitHub release https://github.com/orderrrr/teams-zig/releases/tag/v0.12.0 holds `teams-zig-0.12.0-aarch64-macos.tar.gz` (746,608 bytes, SHA-256 `7585adc9…344f`) and `SHA256SUMS`. Checked after release: downloaded with curl, `shasum -c` OK, unpacked, the usage printed, and an MCP `initialize` reported 0.12.0.
