# Search

Search finds chats by what was said in them, not only by title. Results show one row per chat,
with the matching words highlighted, and open the chat at that message. This document covers the
call, the results in the chat list and sidebar, the Mac's ⌘K palette, and find in a chat.

Where it lives:

- **iPhone:** the chat list's search field (`.searchable`, in the bottom toolbar; `drawerSearch` in
  the design): filter chips, a count line, then one row per chat with a highlighted snippet and
  where it lives. The results replace the history while the field has text. Search Chats (⌥⌘F)
  brings up this page from anywhere in the window.
- **iPad and Mac:** the sidebar's search field shows the same results in the sidebar column.
  Search Chats (⌥⌘F) focuses it, bringing a hidden sidebar out first on iPad. In Bots mode the
  same field filters the Bots instead.
- **Mac:** ⌘K (File → Open Quickly…) opens a glass palette over the window (`macSearch`) with
  Chats and Actions (this fork has no Projects, `docs/projects.md`). On iPhone and iPad, ⌘K opens Quick Open, which jumps to chats, Bots
  and places by name.
- **In a chat:** Find in Chat (⌘F) searches the loaded transcript (§2).

The code: `ChatSearch` (`App/Model/ChatSearch.swift`), `SessionSearch.swift` in HermesKit,
`App/Views/Search/`, and the mock in `Tools/mock-hermes/search.py`.

## 1. Call

`GET /api/sessions/search` on the backend (`hermes serve`, `BackendClient.searchSessions`), the
server Bot Mode connects to (`docs/connecting-and-voice.md` §1). The API server that serves the chat
list has no search, so full-text search needs Bot Mode connected and the gateway online. Hermes's
source: `hermes_cli/web_routers/sessions.py`.

| Param | Use |
|---|---|
| `q` | The typed text, trimmed. Never sent empty. Each word is prefix-matched ("reconn" finds "reconnect"); quoted phrases match exactly |
| `limit` | Hermes defaults to 20 and allows at most 100. The app asks for 100 (All, Chats, Tasks) and 10 per Bot: Hermes over-fetches five messages per result before folding them, so 40 looked only as far back as the newest 200 matches — a chat that says a common word dozens of times fills that window alone and older chats never appear (`ChatSearch.resultLimit`) |
| `profile` | Whose chats: the gateway's own profile (from a `/p/<profile>` address) or none for the active one; a Bot's name for that Bot's chats |
| `sources` / `exclude_sources` | Comma-separated sources (`cron`, `telegram`, `cli`…). Tasks uses `sources=cron`; All, Chats and each Bot's search use `exclude_sources=cron`. Hermes stores scheduled task runs with source `cron` (`SessionSearch.taskSource`), and they show only under Tasks ([inbox.md](inbox.md) §5) |

Hermes finds ID matches first (a pasted chat id finds that chat), then message content, then
titles to fill the remaining places. Results are folded by compression lineage, so a compressed chat
is one row; branches stay separate rows. Each result (`SessionSearchResult`):

- `session_id`: the live chat to open (the newest segment), and `lineage_root`: the first segment,
  which stays the same.
- `title` and `preview`. The preview is the chat's first message as Hermes stored it, cut at 60
  characters; the app drops its photos' lines and what follows them, wherever the cut lands
  ([chat.md](chat.md) §1, `StoredImages.preview`).
- `snippet`: about 40 tokens around the match, with matched words between `>>>` and `<<<`. The
  app draws them in `text-primary` semibold and the rest in `text-secondary`, and removes every
  marker, even unbalanced ones (`SnippetRun.parse`). Markers never show. Hermes indexes the stored
  row, so a message sent with a photo can match on its photo's path or the notes Hermes added for
  the model, and its snippet shows them; the app can't tell them from the person's words in an
  excerpt, so it leaves snippets as they are. Hermes marks the words on its FTS and trigram routes;
  a one- or two-character CJK word goes through a substring scan whose excerpt arrives without
  markers, and the app then marks the words typed in itself (`SessionSearchResult.runs(for:)`), so
  they're highlighted and opening the result still finds its message.
- `role`: who wrote the matched message (`user`, `assistant`, `tool`); empty for ID and title
  matches. When it's `assistant` the snippet starts with "Hermes:" or the Bot's name. A `tool` hit
  is tool output — a file a tool wrote, a command's log — and the chat never draws those rows, so the
  app drops it before it reaches a row: a result about a file a tool wrote reads as noise
  (`SessionSearch.said`).
- `source`, `model`, `session_started`, `last_active`, `message_count`, `archived`, `profile`.
  `last_active` comes from the chat's session row on every result Hermes finds a row for (else it
  is the start): the newer of the turn heartbeat and the newest stored row, so a heartbeat or a
  compaction moves it ([inbox.md](inbox.md) §2). No result says when the matched message was
  written (the content search isn't asked for its `timestamp`). Neither is the time a row shows.

## 2. Behaviour

- **Typing** waits 250 ms after each change, then searches; the request before it is cancelled. A
  new filter searches at once. The previous results stay, dimmed, while the next ones load. With
  full text, a search the gateway hasn't answered in 0.4 s shows the chats whose title matches,
  from the list on the device ("Titles that match · searching what was said…"), and the gateway's
  results replace them when they come: a busy Mac takes its time over a search. On the Mac, the
  sidebar's field and the ⌘K palette's each search the text as typed, never correcting its
  spelling or replacing words in it first.
- **Filter chips** (All / Chats / Bots / Tasks). Bots shows only with a Bot to search.

  | Chip | Search |
  |---|---|
  | All | The gateway's profile, plus one search per Bot (in parallel), newest first by the time each row shows, without task runs. A source that fails is left out while another answers; All fails only when every source fails |
  | Chats | The gateway's profile, without task runs |
  | Bots | One search per Bot, without task runs; each row shows the Bot's face |
  | Tasks | Task runs only (`sources=cron`), without the empty ones: Hermes titles each run after its task, so a task's name finds runs with nothing in them (`ScheduledRuns.shown`). Titles that match while it searches come from the runs the list keeps, never from the chats |

- **Count line:** "4 chats mention “reconnect”". A failed search shows the error there instead.
- **Row** (`searchResultRow`): title (else the preview, else "Untitled chat") and time, the
  highlighted snippet, then where it lives: the Bot's face and name, "Task run · *task name*", or
  "Settled" for a settled (archived) chat, whose title is a shade quieter (`docs/inbox.md` §2a).
  While searching, the inbox's regions give way to these flat results, settled chats included.
- **The time** (`ChatSearch.time(of:)`, `SessionSearchResult.time(row:)`) is the one the chat's
  row shows (`RowTime`, [inbox.md](inbox.md) §2) for a chat the app lists: in the chat list, or a
  Bot's own Bot Chat. A result the app doesn't list shows when its chat
  started. Never `last_active`: a title hit for a chat last spoken in yesterday doesn't read
  "7 min" because Hermes' heartbeat moved, and a result agrees with its chat's row.
- **Picking a result** (a chat, a Bot's chat, here or in the Mac's ⌘K palette) picks
  like its sidebar row ([bots-groups-skills.md](bots-groups-skills.md) §1.2): the result already
  selected shows its screen again.
- **Opening a settled result** leaves it settled: it shows in the inbox's Settled region while
  it's open, never in Main (`docs/inbox.md` §5 Settle).
- **Opening a result** opens the matched chat in its profile (only the canonical Bot Chat opens the Bot screen) and lands on the first
  message that has the snippet's phrase (all its matched words without one; for a plain CJK excerpt,
  the words typed in). If the message isn't
  loaded yet, the app loads up to five older pages to find it, and only then settles for a message
  with all the words, else any of them: a chat's latest rows often have the words but aren't the
  result. It scrolls the message to the middle and flashes it once (`surface` → `canvas`, fading
  over 0.8 s). It goes as soon as the chat's first page is in and the push onto the list has settled,
  so on iPad and the Mac, where the chat opens beside the list, it doesn't wait at all.
- **Empty** (`drawerNoResults`): "No chats mention “…”", with **Search All** when a chip narrowed it, else "Try a
  different word, or a shorter one."
- **Without full text,** chats match by title only (the first message for untitled chats, without
  its photos' lines), every word as a prefix, ignoring case and accents
  (`SessionSearch.titleMatches`), over the chats the list has loaded: All matches the gateway's
  profile and every Bot, Bots only the Bots, and Chats and Tasks the selected profile:
  - offline: "Showing saved chats only. Connect to search everything.";
  - online without Bot Mode: "Searching titles only. Bot Mode searches what was said.";
  - the count line then reads "3 chat titles have “…”".
- **Mac palette** (⌘K, `SearchPalette`): typing uses the same search.
  - With nothing typed it shows Recent Chats (three).
  - Sections: Chats · *n* (at most three, then **Show All Results**, which puts the text in the
    sidebar's search), Projects (at most three), and Actions: New Chat (in the active project) and,
    with a chat open, Find “…” in This Chat.
  - ↑ and ↓ move the selection, Return opens it, ⌘Return opens it in a new window, ⌘1 to ⌘3 open a
    listed project, Esc or a click outside closes it.
- **Find in Chat** (⌘F on the Mac and on iPad with a keyboard): a bar at the top of the chat with
  the field, "2 of 5", previous and next (wrapping around), and Done; Esc closes it. It searches the
  loaded transcript: your messages, the replies and what Hermes said between steps, ignoring case
  and accents. It opens on the newest match, and each match scrolls to the middle and flashes.

## 3. Accessibility

- Each row reads as one button: title, time, "matched: Hermes: *snippet without markers*", then
  where it lives.
- The count line (or "No chats mention “…”") is announced when results change, at most once a
  second (`AccessibilityNotification.Announcement`).
- Text set in the search field by an accessibility client (Voice Control, VoiceOver, automation)
  searches like typed text, also on the Mac when the field isn't being edited (the sidebar's field
  and the ⌘K palette's), so the results, the count line (the palette's "Chats · *n*" heading) and,
  outside the palette, "No chats mention “…”" always name what the field shows.
- Selected chips carry the selected trait. The palette is a modal container labelled "Search" with
  its section titles as headers.

## 4. Acceptance checks

With the mocks (`docs/development.md`: "reconnect" matches seven chats, a task run and a Bot's
chat; `-HERMES_SEARCH` and `-HERMES_PALETTE` type for you):

- Typing "reconn" finds chats that say "reconnect" in any message, not only in titles.
- One row per chat even after the chat was compressed.
- The highlight matches the `>>>` and `<<<` markers, and the markers never show.
- A two-character CJK word (the gateway's substring route, no markers in its snippet) is still
  highlighted in the row, and opening the result lands on the message with it.
- A hit whose matched message is tool output is never a row (the chat doesn't draw that output);
  its chat is left out and the count line counts what's shown.
- Opening a result lands on the message and flashes it, also when it's older than the first page.
- Tasks lists only task runs; Bots shows faces; Search All clears a chip.
- "zsh" finds zsh startup time (dotfiles) by its title, at its last message 32 days ago, not the
  heartbeat 7 minutes ago; "outline" finds the blog post's chat at its last message, not its
  compaction 25 minutes ago.
- With Bot Mode off the status line says titles only; offline it says saved chats only.
- ⌘K opens the palette from any Mac window, and it works with the keyboard alone.

## 5. Setup

Searching what was said needs Bot Mode; without it search finds chats by title
([setup.md](setup.md) §4.7). The line under the results says why: no Bot Mode, a sign-in it waits
for, or Bot Mode not answering. A full-text search that fails shows the titles that match, with the
reason.
