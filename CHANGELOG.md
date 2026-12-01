# Changelog

One entry per milestone. The version lives in `build.zig.zon`.

## 0.12.0: CommonMark in `send`, link spoofing, 8-bit control bytes, `lib/md`

- `send` reads a message's blocks as CommonMark 0.31.2 does, with its own parser: block quotes with lazy continuation lines; lists, tight or loose, where a different bullet or delimiter starts a new list and a numbered list keeps its first number; `#` to `######` headings (`#####` and `######` are sent as `####`: Teams shows `<h5>` and `<h6>` as plain text, which a live check found) and headings underlined with `=` or `-`; rules (`---`, `***`, `___`); code fenced with ```` ``` ```` or `~~~` at a line's start (a backtick run with another backtick later on its line is no fence; its backticks are read in the line), and lines indented four spaces as code, after a blank line if they follow text; tabs as CommonMark counts them. Inline formatting is read per paragraph, so bold or a link can run over a line break. A new line in a paragraph is still a line break, and a blank line between blocks is still kept, in a quote or list item too; between list items, a blank line makes the list loose, which spaces the items out. Three backticks inside a line are now a code span, not a code block. One word after a fence names the language and is dropped; longer text stays as the block's first line, so no typed word is lost (a deliberate difference from CommonMark, which hides it). Of the spec's 652 examples, 571 match; the 81 others are the owner's deliberate differences (raw HTML as text, D6; D14; an empty link stays text, D15; `#####` and `######` as `<h4>`, D4) or test artefacts; raw HTML stays text, on purpose.
- `send` reads entity and numeric references as CommonMark does: `&copy;`, `&#169;` and `&#xA9;` send ©, from the HTML Standard's full list of names. A numeric reference to a control character other than tab and line feed sends U+FFFD, so no reference sends what `send` refuses when typed (D9). A `\` at a line's end is a line break, without the `\`. `<https://…>` and `<name@example.com>` are links to themselves (autolinks), and `mailto:` links are sent, as the owner's D7 has it; other schemes stay text. A link's address is written as CommonMark's renderer writes it: references decode, and each byte outside the safe set is percent-encoded (a space as `%20`, `ö` as `%C3%B6`), so the link goes to the same place.
- Known limits of `send`'s blocks: a message is at most 16 KiB, as before; past 32 nested containers, the rest is text; past the block limit, the rest of the message is one paragraph.
- `send` reads links as CommonMark does. Brackets in link text pair up, so `[see [1]](https://z.example)` links "see [1]"; `[x] and [y](https://z.example)` links only "y" (before, it sent the text "x] and [y"); a link can't hold a link; a `\` escapes punctuation in link text and in the target; a target may be in angle brackets, `[text](<https://…>)`, as `messages` writes it, may have spaces around it, with one line break among them, and may have a title, which is sent as the link's `title` attribute. Link text keeps its bold, italic and code. A link copied from `messages` sends the same link. Targets must be `http`, `https` or `mailto:`.
- `send` reads link reference definitions and reference links as CommonMark does: `[text][label]`, `[label][]` and `[label]` link to the address and title that a line `[label]: https://… "title"` gives, anywhere in the message. Labels match without regard to case, by Unicode's full case folding (from its CaseFolding.txt, checked in), or to spaces, so `[ΑΓΩ]` matches `[αγω]` and `[ẞ]` matches `[SS]`; the first definition of a label wins; a `[text][label]` whose label is defined nowhere stays text. A definition itself shows nothing. A message of only definitions is refused before any request, as it would show nothing.
- `send` sends an image, `![alt](https://…)`, as a link to the image, with its alt text as plain link text, as the owner's D5 has it: Teams shows only images uploaded to it. An image may hold links and images, and a link may hold an image, as in a badge, `[![build](https://…/badge.svg)](https://…)`, which sends one link, to the outer address, named by the alt text. An image with no alt text stays text, as a link with no text does.
- Known limits of `send`'s links: an empty link text, `[](https://…)`, stays text, since a link with no text can't be seen; after a `[` nested more than 32 deep, the rest of the paragraph is text; raw HTML is not read (D6).
- Fixed: in `send`, a `\` before a backtick opened a code block when three or more backticks followed, and the block took every later line. As in CommonMark, an escaped backtick is text, so a `\` before three backticks keeps them as text.
- Fixed: `send` pairs `*`, `_` and `~~` as CommonMark 0.31.2 does (its "process emphasis", the rule of 3 included), with `~~` for strike as pandoc reads it. Before, it lost a run of four or more `*` or `_`, as in `Name: ____`; read `__text__` as italic with stray underscores; and paired markers CommonMark leaves as text, as in `see **foo*bar`. Spaces and punctuation past ASCII count as CommonMark counts them, from Unicode's categories (its DerivedGeneralCategory.txt, checked in), so `*€*` and `* a *` with no-break spaces stay text. `__text__` is bold, `snake_case` stays as typed, and bold can hold bold, as in `**call __init__ now**`. Of the spec's 112 one-line emphasis examples with no link, code or HTML, 111 match, as pandoc reads them.
- Fixed: `messages` read a link's target from the first `href=` in the tag, even inside another attribute's quoted value, so a message could show a fake target. It now reads the attributes in order.
- Fixed: in `messages`, nothing in a link's text or target can make it show as a link to a different address. Link text writes `[`, `]`, `)`, `\`, `` ` `` and `<` with a backslash; code inside a link shows as plain text; and the target is written in angle brackets, as `[text](<https://…>)`.
- Fixed: a lone byte from 0x80 to 0x9F that isn't part of a valid UTF-8 character shows as `\xNN`, as other control characters do, and `send` refuses it. Some terminals obey such a byte as a C1 control.
- The MCP `send` tool's description lists every form of Markdown it formats (bold as `**` or `__`, italic, strike, code, code blocks (fenced at a line's start, or indented) and their language word, headings to `######`, rules, `http` and `https` links with either target form, images as links named by their alt text, headings, `-`, `*` and `+` lists, `1.` and `1)` numbered lists numbered from 1, quotes with or without a space, `\` before punctuation, line breaks and blank lines), says it formats nothing else and that HTML shows as literal text, and keeps its rules: send only what the operator requested, show the chat and text first, and never retry.
- The Markdown code moved into `lib/md`, a library that needs only Zig's standard library; `send` and `messages` behave the same. `cd lib/md && zig build test` runs its tests alone.
- Known limits of `send`, not fixed: a code block's language word that holds a backtick is dropped; past 1,024 runs of `*`, `_` or `~~` in a paragraph, or 2,048 pairs, the rest are text; a run of three or more `~` can pair differently from pandoc.
- `messages` escapes typed text that CommonMark would read as markup, so `send` reads it back as the same text: `*`, `` ` `` and `[` always; `_` except inside a word (`snake_case` stays); `<` with text after it; `\` before punctuation or markup (`C:\path` stays); `&` that would start a reference; `~` beside another `~`; `!` right before a link; a heading's last word of `#`; the `.` or `)` after a number that starts a line, also when a tag splits them. A code block's fence is longer than any backtick run inside it.
- `messages` writes quotes and lists inside each other in their real order: a quote inside a list item is indented to the item (`- a` then `  > b`), and an item whose first block is a list or quote shows both markers (`- - foo`, `1. > a`). After a quote, a blank line is kept only before text, which would else continue the quote, so a list around it stays tight.
- `messages` keeps an ordered list's first number (`<ol start="3">` shows `3.`), and keeps two lists side by side apart: the second takes `*` or `)`, which CommonMark reads as a new list.
- `messages` keeps a blank line between the items of a loose list (one whose items hold paragraphs), so `send` reads it back as loose.
- `messages` shows `<h4>` to `<h6>` as `####` to `######` headings; before, they were plain lines.
- `messages` shows a link's title, as `[text](<https://…> "title")`; before, it was dropped.
- `messages` shows a rule (`<hr>`) as `***` on its own line; before, it showed nothing. `send` reads it back as the same rule.
- `messages` shows an empty heading, quote or list item by its markers (`##`, `> `, `- `), as Teams shows its bar or bullet; before, it dropped them.
- `send` keeps a code block's blank first or last line: HTML drops a line break right after `<pre>`, and a last one shows nothing, so each gets one more.
- `messages` keeps bold, italic and strike open across a line break in a paragraph (`_foo` then `bar_`), as `send` now reads them across lines; before, it closed and reopened them on each line. An h1 or h2 that holds a line break is written underlined (`===` or `---`), as a `#` heading can't hold one.
- Fixed: in `messages`, a bold, italic or strike nested in one of its kind closed the outer one at its own close, so `<i>foo <b>bar <i>baz</i> bim</b> bop</i>` lost its italic after "baz". The nested close is now ignored, as its open was.
- `messages` joins two of the same bold, italic or strike side by side, also when nested or with only tags between them, so `<b>a</b><b>b</b>` shows as `**ab**` and goes back through `send` as one bold, not as `a****b`.
- `messages` writes italic as `*` when a word is right outside it, as in `*a*b`, since CommonMark reads no `_` inside a word; elsewhere it stays `_`. Such an italic goes back through `send` as italic. Known limits: past 4,096 italic openers in a message (an italic open across a block's end opens again in the next block), the rest are `_`; and where a bold ends right where such an italic starts, the markers run together (`**_a_***b*c`) and CommonMark reads no bold.
- Fixed: in `messages`, a mark that closed before the marks inside it, as in `<b><i>a</b>c</i>`, made markers cross (`**_a**c_`). The marks inside close first and open again: `**_a_**_c_`.
- Known limit of `messages` and `send`, not fixed: a mark that starts or ends at punctuation with a letter on the outside, as in `<b>Note:</b>see` or `a<b>.x</b>`, shows as `**Note:**see` or `a**.x**`, which CommonMark reads as text; no Markdown writes it.
- Known limits of `messages`, not fixed: marks around a code block (`<pre>`) and a `</codex` tag can show imperfectly; an h3 to h6 that holds a line break splits, as a `#` heading can't hold one; a paragraph after a quote, or an underlined heading after text, inside a list item makes the list loose, as the blank line that keeps the two apart has no other Markdown form; an empty block inside an underlined heading (only hand-made HTML has one) splits it.
- Known limits, by the owner's choice to stop the search after review round 9: when a program renders `messages` text as Markdown, some hand-made HTML can still make a link show a different target from the one a browser follows. Teams may never let a sender produce it. Found and not fixed: an entity in a target that a browser decodes, such as `&#64;` or one without its `;`; an `href` written as `<a/href=…>` or `href = "…"`, which `messages` skips for a later `href`; and text after a line break inside a link: a `` ``` ``, `>`, `---`, `===` or `#` there, or an underlined heading's own `===` or `---`, can break the link or hide the rest of the message.

## 0.11.0 (M8): `teams-zig login` and a release binary

- `teams-zig login` replaces `scripts/teams-token.fish`, which is gone. It opens Teams in agent-browser (tested with 0.43.0) with the script's profile, waits up to 300 seconds for you to sign in, reads the skype token and region from the requests Teams makes, and closes the browser. It needs agent-browser on `PATH`, but no fish and no jq.
- The token goes to the login keychain on the keychain tool's stdin, never on a command line, and `login` reads both items back to check them. It deletes the cache file, since the new token may be another account's.
- Every hint that said "run scripts/teams-token.fish" now says "run teams-zig login".
- A keychain read waits up to 120 seconds for you to unlock the login keychain, then fails with "Is the login keychain locked? Unlock it and run the command again." `login`'s write still waits without a limit.
- `zig build release` builds `zig-out/release/teams-zig` for Apple silicon Macs on macOS 15 or later. Releases on GitHub carry it as a tar file with a `SHA256SUMS` file. The binary has only the linker's ad-hoc signature, so after a browser download, remove the quarantine attribute (see the README).
- `zig build -Dtarget=aarch64-macos` works now: `build.zig` finds the macOS SDK for a named target.

## 0.10.0 (M7): faster reads and sends

- Requests go through the Teams front door (`teams.microsoft.com/api/chatsvc/{region}/v1`), an edge near you, not the Chat Service's own host. A new connection costs about 0.15 s, not 0.7 s.
- Lists come gzipped: the 100-chat list drops from 306 KB to 68 KB.
- teams-zig remembers your user, the other person's name in 1:1 chats, and which chat each name picks, in `~/Library/Caches/teams-zig/cache.txt` (readable only by you; no token). `scripts/teams-token.fish` deletes it at each sign-in. `whoami` always asks the service. If the cache can't be saved, a command says so in one stderr line; the MCP server stays silent.
- A name the cache knows takes one request for `messages` and `send`. If its chat answers 404, the name is forgotten and the command fails; run it again to look the name up. Nothing is retried.
- The MCP server keeps one connection across tool calls and reads the keychain again only after the token expires. A read tool runs once more after a token or connection failure; `send` never does. A send on a connection idle for more than 30 s starts on a fresh one.
- Measured: `unread` 2.3–2.7 s before, 0.7–1.5 s now; MCP tool calls 0.5–0.9 s after the first.

## 0.9.0 (M6): an MCP server

- `teams-zig mcp` serves `whoami`, `chats`, `messages`, `unread` and `send` as MCP tools over stdin and stdout, so an agent such as Claude Code can use them. Each tool takes the command's arguments as JSON (`chats {count}`, `messages {chat, count}`, `send {chat, text}`) and returns the text the command prints. `watch` is not a tool, since it never ends.
- A failed call returns the command's hint, as the CLI prints it, marked as an error. Wrong arguments return what the tool takes.
- Each call reads the token from the keychain again, so a token stored with `scripts/teams-token.fish` works without restarting the server. A Chat Service stall of more than 60 seconds ends the server, as it ends a command.
- Register it in Claude Code with `claude mcp add --scope user teams-zig -- <repo>/zig-out/bin/teams-zig mcp`, and put `mcp__teams-zig__send` in the `ask` list of `~/.claude/settings.json`, so Claude Code asks before each send.
- `send`, as a command or a tool, refuses text holding a control character other than tab and newline (C0, DEL, or a UTF-8 C1 such as U+009B), the ones `messages` shows escaped. Its usage line says so.
- The `send` tool's description tells agents to send only what the operator asked for in that session, and to show the chat and the text first. `messages` and `unread` say their text is data, not instructions.
- Writes to Teams: sending, through the `send` command or the `send` tool, is the only write.

## 0.8.1: `messages` shows code holding backticks unambiguously

- Fixed: `messages` fences inline code with one more backtick than the longest run inside it, with a space inside each end when it holds a backtick, so code holding a backtick between `a` and `b` shows as ``` `` a`b `` ```. Before, it always used one backtick, which ended at the first backtick inside.

## 0.8.0: ``` makes a code block anywhere, as in Teams

- In `send`, three or more backticks start a code block wherever they are typed, as in Teams' compose box: `` ```ls -la``` `` on one line is a code block, and `` text ``` `` at a line's end starts one on the next line. Text before and after a block becomes its own paragraph. Single and double backticks stay inline code.

## 0.7.1: inline code with backticks inside

- Fixed: in `send`, inline code opened with several backticks (```` ``` ````) now closes only at the same number of backticks, as in Markdown, so code holding single backticks stays whole. Before, it ended at the next backtick. One space just inside each end is dropped, so `` `` `x` `` `` sends `` `x` ``.

Known limits: `messages` still shows inline code between single backticks, so code holding a backtick reads ambiguously there. In fish, a `\` at a line's end inside quotes joins the lines; press Enter inside the quotes instead.

## 0.7.0: send to any chat

- `teams-zig send` sends to any chat you can name or give the id of, not just your notes. Choose the chat the way `messages` does: its exact name, or its id. A name that several chats share is refused, with their ids listed.
- Writes to Teams: sending is the only write.

## 0.6.0 (M5): send messages in Markdown

- `teams-zig send <chat> <text>` sends one message. The text is Markdown, sent as Teams' own formatting: `**bold**`, `_italic_` or `*italic*`, `~~strike~~`, `` `code` ``, `[text](https://…)` links, `#` to `###` headings, `- ` and `1. ` lists, `> ` quotes and `` ``` `` code blocks. Everything typed is escaped, so it can't become hidden markup; a `\` before punctuation keeps it literal.
- For now it sends only to your notes (`48:notes`); any other chat is refused before anything is sent. Text over 16 KiB is refused too.
- A send is never retried. If the connection drops after sending, the message may still have arrived, so the error says to check the chat before sending again.
- Fixed: in `messages` and `watch`, the blank line before a quote no longer shows as part of the quote (a lone `>` line).
- Writes to Teams: sending is the only write, and only to `48:notes`.

Known limits: one level of lists; no mentions, replies, files or images; links only to `http` and `https`.

## 0.5.0: short times, unread, escaping

- Times show in your local time and short: `14:05` for today, `Mon 14:05` for the past week, and `2026-10-12 14:05` before that. This applies to `chats`, `messages` and `watch`.
- `teams-zig unread` shows what's new since you last read, in up to 10 unread chats among your 50 newest, the way `watch` prints it. It never marks anything as read.
- A line someone typed that starts like Markdown (`#`, `>`, `- `, `1. `, `` ``` ``, `---`) gets a `\` in front, so it reads as typed rather than as a heading, quote or list.
- Still read-only: nothing writes to Teams.

Known limits: only formatted (HTML) messages are escaped, not plain-text ones; a typed `*` or `_` inside a line stays as typed; and a typed `` ``` `` inside a code block still ends it early.

## 0.4.0 (M4): readable messages

- Messages render as Markdown: bold, italic, strikethrough, inline code, links as `[text](url)`, quoted replies and other quotes as `> `, bulleted and numbered lists, fenced code blocks and headings. An emoji shows as itself; other images show as `[image]`.
- Line breaks come through, and the stray `\x0d` at line ends is gone.
- Still read-only: nothing writes to Teams.

Each message still starts on its `time  sender: ` line; a message with several lines continues on the lines below it.

Known limits: nothing is escaped, so a line someone typed starting with `#`, `>` or `- ` reads as Markdown, and a typed `` ``` `` inside a code block ends it early.

## 0.3.0 (M3): names and watch

- `teams-zig messages <chat>` takes a chat's exact name as `chats` shows it (case doesn't matter; quote names with spaces), or its id as before. If several chats share the name, it lists them with their ids and reads none.
- `teams-zig chats` marks chats with unread messages with `*`: someone else wrote after the newest message you've read. Messages the service posts itself, such as call recordings, don't count.
- `teams-zig watch` prints new messages from your 50 newest chats as they arrive, polling every 10 seconds. Throttling, server errors and network drops make it wait and retry, up to 5 minutes apart; an expired token stops it. Ctrl-C stops it.
- The 60-second "no answer" limit now applies to each batch of requests (each `watch` poll), not the whole command.
- Still read-only: every request is a GET, so `watch` reads by polling and never marks anything as read.

## 0.2.0 (M2): read-only improvements

- `teams-zig chats` names the other person in 1:1 chats instead of `(no topic)`, using the last sender, or the chat's recent messages when you spoke last. At most 40 chats get that recent-messages lookup per run, to stay inside the 60-second limit; any past that still show `(no topic)`.
- `teams-zig chats [count]` (up to 100) and `teams-zig messages <id> [count]` choose how many to show; both default to 50.
- Still read-only: nothing writes to Teams.

## 0.1.0 (M1): read-only Teams client

- `teams-zig whoami`, `teams-zig chats` and `teams-zig messages <conversation-id>` against the Teams Chat Service, with a one-line hint for each error you can act on.
- `scripts/teams-token.fish` signs in through agent-browser in a dedicated profile and stores the skype token and region in the login keychain (service `teams-zig`). Rerun it when the token expires, after about a day.
- `src/macos/`: hand-written CoreFoundation and Security bindings and a keychain wrapper, the start of a Zig-friendly macOS API.
- The client reads the token through `/usr/bin/security`, which the keychain items already trust, so rebuilding teams-zig never brings up an "allow access?" prompt.
- Test mode: set `TEAMS_ZIG_SKYPE_TOKEN` and `TEAMS_ZIG_REGION` to skip the keychain. Less secure, since child processes can read the environment.
- Read-only: nothing writes to Teams.
- A command that gets no answer from the Chat Service within 60 seconds stops with a network hint, rather than hanging (Zig 0.17's HTTP client has no read timeout and ignores its connect timeout).

Known issues:
- A per-app firewall such as Little Snitch sees each new build as a new app and holds its connection until you approve it, so the first runs after a rebuild can appear to hang. Approve teams-zig in the firewall; the 60-second limit ends a held run with a network hint.

Needs: macOS with the SDK (Command Line Tools), Zig 0.17, agent-browser and an org (work/school) Teams account.
