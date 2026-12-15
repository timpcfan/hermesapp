# Sharing into Hermes (iOS)

Sharing a file, image, PDF, link or plain text from another app's share sheet into Hermes, and
landing it in a new chat or in a Bot Chat on the gateway and profile the person picks. iPhone and
iPad only; the Mac has no share extension in this release.

Two processes take part, and neither sends anything by itself:

1. **The share extension** (`HermesShare.appex`) never touches the network and holds no
   credentials. It reads a snapshot the app wrote, lets the person choose where the share goes,
   copies the items into the App Group's inbox and asks the app to open at the share.
2. **The app** reads the inbox, checks the choice against the gateway as it is now, and puts the
   files and words in that chat's composer. The person taps Send; sending goes through the
   existing path ([chat.md](chat.md) §2), with no second way to send.

| Code | What it is |
|---|---|
| `HermesKit/Sharing` | The rules, with tests: `ShareManifest` (what a share is), `ShareInbox` (the folder layout, the 20 MB limit, taking a share out), `ShareSnapshot` (what the extension may offer, and when it is stale), `ShareLink` (`hermesapp://share?inbox=`), `ShareDestination` (the choice checked against the live gateway), `ShareItemType` / `ShareItemLoader` (which type to read from an `NSItemProvider`) |
| `Share/ShareViewController.swift` | The extension's host: the items, the `open` attempt, the saved notice |
| `Share/ShareModel.swift` | The extension's state: the snapshot it read, the attachments, the profile, the note |
| `Share/ShareView.swift` | The extension's screen |
| `App/Model/ShareArrival.swift` | The app's side: writing the snapshot, scanning the inbox, landing a share in a composer |
| `App/Views/Composer/ComposerView.swift`, `App/Views/Chat/ChatScreen.swift` | The line above the field and the banner under the top bar |

## 1. The App Group

The app and the extension share one App Group container (`HermesAppGroup` in each target's
Info.plist, resolved by `HermesPush.PushShared`). The extension's entitlements hold that group and
nothing else: no keychain group, because it never touches a key.

```
<group container>/ShareInbox/<uuid>/manifest.json
<group container>/ShareInbox/<uuid>/<stored file name>
```

The manifest is written last, so a folder without one is an unfinished share and is left alone. A
share is taken out only once it is in a composer (§4).

## 2. The manifest

`ShareManifest` carries what the person chose and nothing else: the format's version, the inbox
id, when it was written, the extension's build, the gateway's id, the profile, the destination,
the note, and the items. Each item is a file copied into the folder, a link, or plain text. Links
and text go into the field as words; a file's `kind` says what it is to the app: an image becomes
an image attachment, a PDF and anything else a file ([composer.md](composer.md) §1).

The destination is a new chat or the Bot Chat of the profile the person picked. The format has one
more case, a chat by its stable key (`ShareManifest.Destination`), which the extension no longer
writes: there is no list to pick a chat from any more. It is read all the same, because a share
saved by an earlier build may still name one and must still land (§5). It is kept for that, and is
not a feature: nothing in the app can produce one.

`openedApp` records whether the extension got the app to open. The extension writes the
manifest before it tries and again once it knows. **Nothing in the app reads it to decide what to
do**: it is there for a bug report.

A manifest that is not JSON, belongs to another inbox, or names a newer format version is refused
(`ShareInbox.Failure.badManifest`), and so is a file name that would leave the folder. A file over
20 MB is refused (`tooLarge`), as the extension already refuses to add one.

## 3. The snapshot

The extension can't reach the gateway, so the app writes what it may offer into the App Group's
`UserDefaults` (`ShareSnapshotStore`): for each gateway its id, name, home profile, the profile
that got the last share, and its profiles in the New Chat menu's order ([inbox.md](inbox.md) §9),
each with the name its Bot is shown under when that profile has a Bot Chat, plus when the snapshot
was written and the app's build.

**No address, key, token or message text goes in.** The gateway's id is the app's own
`BotConfiguration.id`, not its URL. No chat is in it either: a share goes into a new chat or into
the picked profile's Bot Chat, so there is nothing else to pick from.

A snapshot older than seven days is stale (`ShareSnapshot.isStale`); so is one written in the
future, which means the device's clock moved. A stale snapshot offers no gateways or profiles, and
the extension says the list is out of date and to open Hermes once; so does a missing snapshot or
one this build's extension can't read.

The app writes the snapshot when a gateway's roster connects, when its profiles are added, removed
or renamed, when one of them gains or loses its Bot Chat, and shortly after its chat list changes,
because the menu's order follows how many chats each profile has (`BotWorkspace.shareSnapshotChanged`,
which waits a second and writes once). It is encoded with `ShareSnapshot.encoded()`, whose `Date`
format the extension's decoder expects.

## 4. The extension's screen

Native controls throughout: a `NavigationStack` with **Cancel** on the left, **Continue** on the
right, and a `List` of sections.

- **Attachments**: one row per item (thumbnail or type, name, size). A file over 20 MB is not
  added, and its row says the size and why.
- **Gateway**: hidden when the person has one gateway.
- **Profile**: a menu in the app's own order (most used nearest the thumb, the gateway's own
  marked as the default and last). It shows no chat counts. It is never locked.
- **Send to**: a new chat, or the Bot Chat of the profile picked above, named for that Bot
  (`Bot Chat · Hermes`). When the picked profile has no Bot Chat the row shows "New chat" and
  there is nothing else to pick. Picking a Bot Chat doesn't fix the Profile row: moving the row
  moves the Bot with it, and a profile without a Bot Chat goes back to a new chat. There is no list
  of Bots and no list of recent chats.
- **Note**: optional.

When the snapshot is stale, unreadable or missing, the Destination section says to open Hermes
once instead of showing empty pickers; **Continue** stays off until a fresh snapshot lists a
gateway.

**Continue** copies each item into `ShareInbox/<uuid>/`, writes the manifest, tries to open the app
at `"<scheme>://share?inbox=<uuid>"`, writes the manifest again with what that returned, and
completes the request. When the app doesn't come up, the extension says the share is saved and to
open Hermes to send it.

Opening the app takes two routes. `NSExtensionContext.open` is documented for **Today and iMessage
extensions only**, so on a share extension it returns `false` — on the iOS 27 simulator and on a
device alike, and SpringBoard never receives the request. The extension then asks the app that hosts
it: it walks the responder chain to the shared `UIApplication` and calls
`open(_:options:completionHandler:)` (the deprecated `openURL(_:)` is refused since iOS 18). That is
the route other apps use to jump straight into themselves; it is not part of the documented extension
API, so App Review may object (2.5.1). The app does not depend on either route (§5).

## 5. Landing a share

The app looks in the inbox when it opens, each time it comes to the front, and when a
`hermesapp://share?inbox=<uuid>` link names a share (`RootView.openShareLink`, inside
`PairingLink.acceptedSchemes`). The link carries an inbox id and nothing else, so opening it lands
what is there and starts nothing.

`ShareArrival` lands **one share at a time**, the oldest waiting unless the link names another:

1. A share already in a composer stays there until that composer is empty again (the message was
   sent, or the person cleared it); only then does the next one come in.
2. The gateway is asked to connect if it isn't. The share waits up to **8 seconds** (polling every
   250 ms) and stays in the inbox the whole time.
3. The choice is checked against the live gateway (`ShareDestination.resolve`):
   - a profile that is gone falls back to the gateway's own, and the line above the field says so;
   - a profile the roster hasn't listed yet makes the share wait rather than go somewhere else;
   - a Bot Chat is that Bot's own, whatever the Profile row said: a Bot that is gone becomes a new
     chat in the gateway's own profile, and the line says so;
   - a chat a share from an earlier build names decides by itself whether it is still there (§2):
     a chat that is still there takes the share whatever the Profile row said, one that was
     archived or deleted becomes a new chat. Each of those says so in the line as well.
4. The chat opens, and the files and words go in its composer only when the composer is empty. A
   share for another gateway or another chat never joins the one already there.
5. `ShareInbox.consume` takes the share out of the inbox once it is in the composer. Anything that
   failed stays for the next time the app opens. All of a share's files are read before any goes
   into the composer, so a file that can't be read leaves the composer untouched, and only one take
   of a share runs at a time.

Only one share is arrived at a time: a scan triggered while one is arriving is folded into one
fresh look after it finishes.

The chat a share lands in is put on screen. A chat and the new-chat draft are Chats-mode screens,
so the mode is put on screen first (`BotWorkspace.show(mode:)`) when the gateway was left on Bots;
a Bot Chat is the Bots mode's own screen. That isn't the person switching: the mode they chose
stays saved for the next launch, and the other mode's remembered selection isn't restored under
the screen that opens.

A gateway that was removed from the app leaves the share in the inbox: it never lands in another
gateway's chat, and it doesn't hold up shares for gateways that are still in the app.

The model follows the profile the share goes to (`BotWorkspace.preferredModel(for:)`), not the one
the open chat had. The profile the last share went to is kept under `share.lastProfile.<botID>`
(`ShareSnapshotStore.rememberLastShareProfile`), so it never changes the profile New Chat starts
in (`preferredNewChatProfile`).

## 6. What the chat shows

- **The line above the field** (`ComposerStrip` in `ComposerView`): "From a share · N files ·
  <profile>", or "· an existing chat" when the share goes into a chat that exists, plus "· N more
  shares waiting to be sent" while others wait in the inbox. A change of destination is added under
  it. It has **no close button** and goes once the message is sent or the composer is emptied.
- **The banner under the top bar** (`ShareWaitingBanner` in `ChatScreen`), while the share waits
  for its gateway: "Connecting to <gateway>… Your share is saved, and goes in the composer once
  it's connected. It won't be lost." After 8 seconds: "<gateway> isn't connected. Your share is
  saved, and goes in the composer once it is." There is no button: the app reconnects by itself
  and scans the inbox again each time it comes to the front.
- **While the share waits** the composer holds nothing of it, so there is no line above the field:
  the banner says the share is saved. Send is not disabled: a message the person writes meanwhile
  waits for the gateway like any other ([chat.md](chat.md) §4), and the status beside the model
  chip says the gateway isn't connected, as it does for any offline chat.
- **Once the share has landed** and the gateway then goes away, nothing is special: the message
  waits in the outbox and Up Next like any other.
- **An API-server-only connection** (no Bot Mode) can't take a file that isn't text. The file is
  not attached and the chat's banner says so and names Bot Mode as the fix.

## 7. Hermes calls

None. The extension makes no call at all. The app makes the calls it already makes when a message
is sent: `session.create` / `session.resume` with the profile, then `file.attach`, `pdf.attach` or
`image.attach_bytes`, then `prompt.submit`. Which profile a file lands in is decided by the
session, on the server.

## 8. Acceptance checks

- The extension's screen lists no chat and no list of Bots: only the gateway (when there is more
  than one), the profile, "Send to" (New chat, or the Bot Chat of that profile when it has one) and
  the note.
- A file shared from Files lands as a file chip in the composer of a new chat in the chosen
  profile, with the line above the field, and nothing is sent until Send is tapped.
- A share sent to the picked profile's Bot Chat lands in that Bot's chat, with "· an existing
  chat" in the line, and the Bot follows the Profile row.
- A profile without a Bot Chat offers only a new chat, and picking it while a Bot Chat was chosen
  goes back to a new chat.
- A link or plain text lands as words in the field.
- A share for a profile that has since been deleted lands in the gateway's own profile, and the
  line says so.
- A share for a Bot Chat whose Bot is gone lands in a new chat in the gateway's own profile, and
  the line says so.
- A share saved by an earlier build for a chat by key still lands in that chat, and its profile is
  that chat's.
- With the gateway unreachable, the banner appears, the share stays in the inbox, and the share
  lands once the gateway answers.
- Two shares for different places land one after the other, never in the same field.
- The snapshot and the manifest hold no address, key or message text.

## 9. Setup

Nothing to set up beyond the app: the extension ships inside it. Sharing needs a gateway in the
app, and a file other than text needs Bot Mode on that gateway ([setup.md](setup.md)). A
development build's App Group is only shared with a build signed by the same team, so a
self-signed package needs its own group id.
