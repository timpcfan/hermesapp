# Composer and voice

This document covers the composer (the panel where the person writes, attaches and sends), what
each control does and which Hermes call it maps to, dictation into the field, and where Talk starts.
Messages sent while a turn runs are in [follow-ups.md](follow-ups.md); commands, skills and the
pills in the field are in [commands-and-references.md](commands-and-references.md).

Code: `App/Views/Composer/ComposerView.swift` (the panel and its controls), `PillTextView.swift`
(the text field), `SlashMenu.swift`, `FollowUpComposer.swift`, `ProjectChip.swift`;
`App/Support/DictationController.swift` (speech to text), `VoiceRecorderViews.swift` (voice
messages), `App/Audio/` (the engine, transcription, voices, the recorder and Listen); `App/Model/TalkSession.swift`,
`TalkCenter.swift` and `App/Views/Talk/` (Talk). The audio design is in [voice.md](voice.md). Names in backticks such as `composerEditing`
are the design's component names, used in code comments.

A chat sends over one of two transports (see [chat.md](chat.md) §2): the backend's JSON-RPC
socket ("gateway protocol", whenever the gateway has a linked Hermes backend, and always for Bot
Chats), or the gateway's API server. Several controls only exist on the first.

## 1. Layout

One floating Liquid Glass panel (regular glass, corner radius 28 at the default text size, see
below). Top to bottom, each row appears only when it has content:

1. The queue tray (Send Next, [follow-ups.md](follow-ups.md) §4)
2. A strip for what the field is doing: editing a queued message (`composerQueueEditing`),
   steering a helper (`helperSteer`), Edit and Resend ("Editing · goes in a new chat; this one stays",
   `composerEditing`), or a message given back by Undo ("Undone · your message is back to edit")
3. Image thumbnails
4. Skill chips (up to five, `composerSkills`), then file and PDF chips (`composerFiles`)
5. The text field, with Bot and gateway-file pills inline
6. The command hint line, in command mode (`composerCommand`)
7. Controls: **+**, the model chip (the model and its reasoning; the mode chip appears beside it
   while a turn runs and the field has content), the
   background-process chip (`processChip`, [background-processes.md](background-processes.md)
   §5), the project chip (`projectChip`, [projects.md](projects.md)), a spacer, a short status
   when the gateway is busy, connecting or needs a sign-in, **Dictate**, then one trailing
   button. Bot Chats have no model chip, and its slot takes no room until the mode chip shows
   in it. While dictating, the whole controls row becomes the dictation row (§3). Holding
   Dictate records a voice message instead: the field and controls become the recorder, locked
   and Review panels ([voice.md](voice.md) §2).

   On iPhone and iPad a line for what a share from another app put here ("From a share · N files ·
   <profile>", [share.md](share.md) §6) sits above the images. It has no close button and goes
   once the message is sent or the composer is emptied.

   The composer grows with the text (`composerTypeLarge`, `composerTypeAX1`, `composerTypeAX3`,
   `composerTypeAX5`, `composerTypeAX5Busy`, `composerTypeAX5Pad`; the sizes are
   `ComposerSizing`). +, Dictate, the trailing button and the dictation row's buttons are 36 pt
   circles at Large, the default, and grow 2 pt a size to 52 pt at AX5; their glyphs grow with
   them and keep their size against the circle (the design draws each glyph's frame at half its
   circle, 18 pt at Large and 26 pt at AX5; the + symbol draws at 16 pt at Large and 23 pt at
   AX5). Each has a hit area of at least 44 pt, centered on the circle, and so does the close
   button on a dictation error. The panel's corner radius follows the buttons, half a button plus
   10 pt: 28 at Large, 36 at AX5. The buttons and chips on the controls row are 8 pt apart at
   every size. The chips (the model chip, the mode chip, the process chip, the project
   chip and the status) grow until the first accessibility size, AX1, and stop there at 44 pt
   tall, with 20 pt glyphs, a 21 pt running dot and a 28 pt project tile; a long press shows a
   chip large (the Large Content Viewer).

   Up to xxxLarge, and on iPad and the Mac at every size, the controls are one row and it is
   never wider than the panel: when it runs out of room, the process chip truncates first, then
   the project chip (its branch before its name), then the model chip's name (its model name
   before its reasoning glyph). From AX1 in a compact width (an
   iPhone, an iPad in Slide Over), the chips move to their own row (`chipRow`) under the field,
   8 pt apart: it scrolls sideways within the panel's edges and never truncates, a chip that isn't shown takes no room,
   and the project chip stays beside the mode chip while a turn runs. The controls row under it
   keeps +, the status, Dictate and the trailing button. VoiceOver and the keyboard
   go field, chips, +, Dictate, then the trailing button, and VoiceOver reads each chip's full
   label. The Mac keeps the Large sizes at every text size.

   At the accessibility sizes the field's placeholder ("Reply to Hermes…") wraps and the field
   grows to hold it, rather than cutting it off.

The model chip (`composerModelChip`) is the one control for how the next turn sends: the model's
name and, before it, its reasoning as `cellularbars` with whole bars lit (`symbolVariableValueMode`
`.color`; Auto is `a.circle`, and a model that doesn't reason has no glyph beside its name). The level itself is
never written on the chip; it is the chip's accessibility value and the picker's. Tapping it opens
the picker: on iPhone a sheet with the model list and the reasoning controls pinned under it (the
Auto switch and the seven-tick slider, Off…Max, whose ticks sit under the thumb's stops); on the
Mac a two-column popover, the models on the left and Auto plus the seven levels on the right. A
model row names the model, the id the gateway sends with under it (`anthropic/claude-sonnet-4.6`),
then the provider and price: both platforms show that id, so two models whose names read alike can
be told apart.
Picking a level leaves the picker open, picking a model closes it. Off is unavailable for a model
whose `can_disable_reasoning` is false, and a model that doesn't reason disables the reasoning
controls and says why. While a turn runs the chip keeps only its reasoning glyph (unlit, dimmed
bars for a model that doesn't reason, so the chip is never empty) and the mode chip takes the
words' place; the glyph still opens the picker. A Bot Chat and the answer composer have
no model chip, and the `/model` command is unchanged. The gateway's model list is read when the
chip appears, once per profile.

Menus that grow up from the composer (the "/" and "@" menus, a group chat's members) never pass
the top bar or a banner under it, with the keyboard up or down: each is as tall as its rows, at
most 440 pt, and at most the room between the bar's bottom edge and the composer less 8 pt
(`ComposerMenuRoom`); what doesn't fit scrolls inside it. The chat screens measure where the bar
ends (`composerCeiling`), the composer measures its own top (`ComposerTop`, read only by the menu,
so the keyboard moving doesn't redraw the composer), and the bar's height is never animated. The
chat's jump pill sits in the same room: while a menu leaves it none, it steps aside rather than
rise over the top bar.

The trailing button is the only tinted control:

| Situation | Trailing button |
|---|---|
| Field empty, nothing attached | Talk (waveform) |
| Text, images, files, skills or a command present | Send (arrow) |
| Nothing running, field empty, messages queued after a Stop | Send: sends the first queued message |
| A turn is running, field empty | Stop |
| A turn is running, field has content | Send, read to VoiceOver as "Send, Steer" (the mode it will use) |
| Dictating | Done (checkmark), at the end of the dictation row |

Where Talk isn't offered (a helper's page, the Mac project home), the trailing button is a
disabled Send instead of the waveform.

Offline, the panel dims to half opacity and +, Dictate and the trailing button are disabled.

## 2. What each control does

| Control | Behaviour | Hermes |
|---|---|---|
| Send | Submits the text with its images, files and skills; the message appears at once and the chat turns the page ([chat.md](chat.md) §4). If the turn can't start, everything goes back into the field | Gateway protocol: `session.create` or `session.resume`, then `prompt.submit {session_id, text}` (see below). API server: `POST /v1/runs {input, session_id, model, provider, model_options}` with an `Idempotency-Key`, or `POST /api/sessions/{id}/chat/stream` when there are images |
| Stop | Interrupts the running turn; queued messages wait for a Send. On the legacy dispatcher, what the gateway's own queue held comes back first in Up Next, Not sent, and a receipt names helpers stopped and an approval declined with it; the session authority keeps its queue and runs it next ([follow-ups.md](follow-ups.md) §4) | `session.interrupt {session_id}` (on the session authority `{session_id, execution_generation, profile}`, naming the turn on screen), or `POST /v1/runs/{id}/stop` (retried while a queued run answers 409). If no end arrives, the app marks the turn stopped after 12 s (15 s over the API server); on the session authority it waits for Hermes's own end, and a refused Stop leaves the turn running |
| + → Photos, Camera, Paste | Choose up to four photos from Photos (images only; Live Photos attach straight to the composer as still images). Attach images (Camera on iPhone and iPad; Paste takes an image from the clipboard). Images are scaled to 1600 px and kept as JPEG. Disabled where the chat can't send images | `image.attach_bytes {session_id, content_base64, filename}` per image at send time. Over the API server, images need the gateway's session chat stream |
| + → Videos (and videos from Files) | Choose up to four videos from Photos (videos only; disabled without a connected Hermes server) or pick videos from Files. On iPhone, iPad and Mac each picked video opens a local pre-send trim sheet (sequentially for multi-video picks, while photos and files can still be combined in the same draft). Sources over 20 MB stay on disk as temporary files and can be trimmed down to 20 MB; the person can preview the selected interval, choose **Use Clip** (re-encoded to exact bounds with orientation and audio preserved) or **Use Full Video**, or **Cancel** to skip without uploading. Confirmed clips appear as removable file chips and wait in the composer until Send. Switching chats cancels pending trims and cleans up temporary files. During a reply use Send Next. | `media.attach_bytes {session_id, profile?, filename, ext, content_base64}` on Send, for MP4, MOV, M4V, MKV, AVI, MPEG, MPG, 3GP, WMV, FLV or WebM. Hermes 1.0.6 reports `attached`, `kind`, `bytes` and `path`. The session authority also returns `mime` for the prompt. A missing method, invalid receipt or unsupported type leaves the message unsent with an explanation. The API server alone cannot send videos. |
| + → Files | Attach files, videos or PDFs from the device, up to 20 MB each; images picked here become image attachments. A file in iCloud Drive or another provider is downloaded first; a package or folder (a Pages document) goes as a zip of it. A file that can't be read or downloaded, or a pick Files couldn't hand over, says so in an alert. When Hermes refuses a file at send time, everything goes back into the field and the banner says why in plain words, with the file's name (a full disk, over Hermes's cap, a file that arrived broken, a Hermes without uploads), never the raw error. A Hermes before 0.23.1 reads a file in one socket message of at most 16 MiB, so a file over 12 MB isn't sent to it: the banner says it's larger than this Hermes takes until Hermes is updated. A chat whose session Hermes closed meanwhile resumes and uploads again, once | `pdf.attach {session_id, content_base64, filename}` sends a PDF's pages as images; any other document, or a PDF the gateway can't render, goes with `file.attach {session_id, data_url, name}` and the prompt carries its `@file:` reference. A file over 12 MB waits for `/api/status`'s `version` first. A 4001 "session not found" on an upload resumes the chat (`session.resume`) and uploads everything again. The API server has no upload: text files and PDFs with a text layer go inline after the message, anything else is refused with an alert |
| + → File on Gateway… | Puts `@` in the field to pick a file on the Hermes machine; the same as typing `@path`. Gateway protocol only, not in Bot Chats | `complete.path` |
| + → Skills…, Commands… | Put `/` in the field and open the slash menu (Skills… opens the full skill list). Shown over the gateway protocol when the gateway has skills | the catalog from `commands.catalog` and `complete.slash`; see [commands-and-references.md](commands-and-references.md) |
| Model chip | The model the next turn sends with, and its reasoning as whole signal bars. Its picker chooses both: reasoning is Auto, Off, Minimal, Low, Medium, High, Extra High or Max, applied when the next turn starts; a model closes the picker because the model moves the chat. On Hermes 1.0 a model that declares its levels offers Off and only those, and a level it doesn't declare shows as the one Hermes runs ([sessions-and-models.md](sessions-and-models.md) §4) | Gateway protocol: `config.set {session_id, key: "reasoning", value}` when it changed, and the model picker's own calls; API server: `model_options.reasoning_effort` |
| Typing `/` | A query capsule in the field and the slash menu above the composer, filtered on the device | — |
| Picking a command that takes an argument | Command mode: command pill, argument placeholder, hint line; Send disabled until the argument is there (`composerCommand`) | on Send: the app's own handling, or `slash.exec` / `command.dispatch` |
| Typing `@`, picking a Bot or path | A query capsule, then an atomic pill inline (`composerReferences`) | `complete.path {word, session_id}` for files (debounced, up to 12 items); the roster for Bots |
| Mode chip (turn running, field has content) | How Send delivers this message: Steer, Redirect, Send Next, Ask Aside, Run in Background (`FollowUps.modeMenu`) | `session.steer`, `session.redirect`, `prompt.submit {queued: true}` at turn end, `prompt.btw`, `prompt.background`; [follow-ups.md](follow-ups.md) |
| Queue tray | Messages waiting for the turn to end; reorder, edit, Steer Now, Remove | held by the app, sent one per turn |

Over the gateway protocol, Send also sets the chat's model and reasoning effort on its session when
they changed (`config.set` with `key: "model"`, value `"<model> --provider <provider>"`, and
`key: "reasoning"`), and expands skills with `command.dispatch {name, arg, session_id}`, whose
`message` becomes the prompt ([commands-and-references.md](commands-and-references.md) §4). If
the backend no longer knows the session, the app resumes it and sends once more. If the socket
refuses a normal chat's turn before anything started, the turn goes to the API server instead.

When `gateway.ready` says `session_authority: true` (Hermes Agent 0.23.3 and newer, Bot Mode
backends), `prompt.submit` also carries a `submission_id`. The app mints it once per message and
sends the same one when it resends that message after a resume, so Hermes admits it once. Besides a
session it no longer has (`not_found`), the authority refuses a message with 4001
`permission_denied` when this socket hasn't resumed the chat, as after a reconnect: it refuses
before taking anything, so the app resumes and sends once more there too. Photos uploaded with the
message (`image.attach_bytes`) are refused the same way and uploaded again after the same resume. A
Bot's chat names that Bot's `profile` on every message and upload, as its resume does, queued
messages and notification replies included: without it the authority looks for the chat on the
gateway's own Bot and refuses it `permission_denied`, even right after the resume. The authority
stages photos and videos. Each message, including a queued message, names its own media in
`attachments` by path and MIME type. The ten slots are shared. A larger selection stays unsent in
the field or in Up Next and explains the limit without Try Again (`refusedBannerSettle`,
docs/chat.md §4d). Send Again is a new message with a new id. Other sockets get exactly the keys they always got: their
`prompt.submit` refuses any key it doesn't know with error 4000.

Attachments are uploaded only when the message is sent, so removing one from the composer needs
no call. The legacy dispatcher holds videos for the next prompt on the runtime. A stale runtime
needs a fresh upload after resume, and `image.detach` takes clips back by path after a refusal.

Not built yet: Hermes' `image.generate` and `image.detach`.

## 3. Dictation (speech to text)

Words are transcribed **on the device** and land in the field as normal text. Nothing is sent
until the person taps Send. Dictation holds the audio coordinator's dictation role while it
listens ([voice.md](voice.md) §7): it never sets up the audio session itself, and during a call
it's refused ("Dictation is off during a call").

- Tapping Dictate turns the controls row into the dictation row (`dictationLive`): Cancel, a live
  level meter, the language, the elapsed time and Done. The words land at the caret (over a
  selection), the newest lighter until they settle; typing carries on around them, because the
  dictated span is marked in the field (`PillTextController.beginDictation`).
- Done keeps the words as ordinary text, with the field focused. Cancel takes out only the
  dictated words. There is no silence timeout or time limit.
- The language chip lists the languages on the device, Device Language and Add Language (the
  ones that can download); picking one keeps what was heard and listens again in it. Holding
  the microphone records a voice message ([voice.md](voice.md) §2), so the language switch lives
  in the dictation row rather than on a long press.
- Group chats have Dictate and voice messages too; a voice message there sends its transcript,
  as group chats carry text.
- Speech: `SpeechAnalyzer` with a `DictationTranscriber` (progressive long dictation,
  punctuation, emoji) for the device's language, falling back to US English, fed from the
  coordinator's microphone tap (`SpeechInput`).
- The speech model downloads on first use (`AssetInventory`): the row says "Downloading English
  for dictation · 40%" with a bar.
- It works offline: Dictate stays enabled when the gateway can't be reached.
- Failures are shown in the row, with Try Again and close.
- The level meter follows the audio's power (−50 to 0 dB), updated about 20 times a second.
- Permissions: the microphone, asked on first use. On-device transcription needs no
  speech-recognition permission. If the microphone is off, an alert says "Microphone is off for
  Hermes", with Open Settings on iPhone and iPad.

## 4. Talk

A call with Hermes or a Bot, in the same chat: every spoken turn is a normal message (marked
Spoken), and the reply is read in the Bot's own voice. It opens from the trailing waveform button,
or Chat → Talk (⌥⌘V). The call lives outside the chat: minimising it (the chevron, swiping down)
keeps it going with a pill at the top of the chat ("Type into the call" in the field), and it
survives leaving the chat and the app going to the background. Everything about it, including
its states, audio and system integration, is in [voice.md](voice.md) §4.

## 5. Platform notes

- **Send with Return** (Settings → Chat, on by default): with a hardware keyboard, Return sends
  and Shift-Return starts a new line. The on-screen keyboard's Return always inserts a new line.
- **iPhone (compact width) and Mac (collapsed composer):** While reading back in a chat that
  fills the screen, the bottom bar folds into floating glass controls (`ComposerCollapse`,
  [chat.md](chat.md) §4). On **iPhone**, it becomes two 44 pt round glass buttons at the bottom
  corners (16 pt from each edge): `↓` on the left to jump to unread/latest, and `bubble.left` on
  the right to expand and focus the composer (with an orange dot whenever text, attachments,
  files, idle skills, quotes, an edit, a command or queued follow-ups are waiting). Raising the
  keyboard hides both buttons, and they return once the keyboard dismisses if the chat is still
  scrolled away. On **Mac**, it becomes one bottom-right 92×44 pt glass capsule with `↓` on the
  left (unread badge at top-leading) and `bubble.left` on the right (orange draft dot at
  top-trailing) separated by a hairline divider. Unlike iPhone, the Mac folds only after an
  active upward scroll away from the bottom (opening at unread, search results, warm restore or
  a growing reply never auto-folds it); idle first-responder focus does not block folding, while
  explicitly expanding and focusing the bar (Reply, Quote or Edit) holds it open until focus
  leaves (excluding transient popovers or sheets), the person clicks the transcript body, or the
  chat returns to the bottom (which clears the expansion without stealing focus). On both
  platforms, scrolling back to the end brings the full bar back without an extra pull and keeps
  the last reply visible; empty or short chats, approval/request cards, active Listen playback,
  dictation or voice recording, active composer popovers/sheets/imports and the post-send glide
  keep the bar expanded. **iPad** (including Slide Over) keeps the full bar.
- **iPad** (and iPhone with a hardware keyboard): ⌥Return opens the send-mode menu while a turn
  runs, ⌘Return sends as Send Next while a turn runs and sends otherwise, whether or not Return
  sends ([follow-ups.md](follow-ups.md) §4a).
- **Mac:** ⌥Return sends next and ⌘Return redirects while a turn runs; ⌘. (Chat → Stop
  Responding) stops; ⌥⌘V starts Talk, and ends it while a call runs. Dictate is the button only; it has no shortcut of
  its own.
- **A narrow Mac window** (under 700 pt, `macNarrow480`): the processes chip shows only its
  count and the project chip drops its branch, so Send keeps its place (`docs/chat.md` §4).
- The slash and `@` menus follow the arrow keys, Tab and Escape, with key hints on iPad and Mac.
- **Paste** (⌘V, Edit ▸ Paste, the field's edit menu): files copied in the Finder or the Files
  app attach as files (pictures among them as pictures); a copied picture attaches as a picture,
  even with its address alongside it (a browser's Copy Image); text goes into the field (pasted
  `@handle`s and `@file:` paths become pills), and wins over a picture of itself (Pages, Numbers).
  `PastePlan` decides. A chat that can't send pictures says so instead. Pastes always land in the
  chat on screen: the field outlives a switch to another chat.
- **Drag and drop:** images dropped on the chat attach on every platform, where the chat can send
  pictures (elsewhere the drop is refused). Not built yet: dropping other files.
- **Input methods** (Pinyin, Kana, Korean, the accent popup): the word being composed sits in
  the field as marked text until it's chosen. The composer never writes the draft over it, so a
  reply streaming in or a chat list update leaves the word and the caret where they are. The
  placeholder follows the field and hides with the first letter composed, so it never sits under
  the word. The Mac reports the field changed only when the word is chosen, so the draft catches
  up then (or when it's cancelled); the iPhone and iPad report each letter. A draft changed from
  elsewhere while a word is composed (sent, cleared, a reference inserted) goes into the field
  once the word is chosen or cancelled, unless the field already shows it. `ComposerFieldSync`
  decides.

## 6. Acceptance checks

- The trailing button follows the table in §1 in every state.
- Dictated text can be edited before sending, and Cancel restores the field.
- A follow-up sent with each mode reaches Hermes as [follow-ups.md](follow-ups.md) §1 says.
- Talk turns appear in the transcript like typed ones, marked Spoken.
- Denied microphone permission never leaves the person stuck: Type Instead and End both work.
- Nothing typed or attached is lost when a send fails: it is back in the field.
- With Pinyin, while a reply streams: type 你好世界, put the caret after 你好 and compose "dajia".
  The letters stay marked and the caret stays put; choosing 大家 gives 你好大家世界 with the caret
  after 大家, on the Mac, iPhone and iPad (`-HERMES_IME`, [development.md](development.md)).
- With Pinyin in an empty field, the placeholder ("Ask Hermes anything") hides with the first
  letter composed and comes back only if the word is cancelled, on all three platforms.
- A PDF and another file attach from Files and send; Hermes receives both, and a file it refuses
  comes back with the reason in plain words (the mock's "refuseupload" and "toolarge" names).
- After `POST /api/mock/close-sessions`, a PDF and another file still send; on a mock started with
  its default `--hermes-version 0.21.6`, a file over 12 MB comes back with the update-Hermes reason
  and the socket stays up.
- Light, dark and Increase Contrast match the design.
- With the keyboard up on the smallest iPhone, typing "/" opens a menu that ends below the top bar
  and scrolls; the same on iPad, the Mac and in a group chat's "@" menu.
- At the largest text size on the largest iPhone, in a new chat and a project chat, with the
  keyboard up and down, +, Dictate and Talk or Send are on screen, the project chip truncates,
  and a long press on a chip shows it large.

## 7. Setup

Dictation and voice messages need the microphone ([setup.md](setup.md) §4.15); the camera button
needs the camera. Talk's setup is [voice.md](voice.md) §6.1.
