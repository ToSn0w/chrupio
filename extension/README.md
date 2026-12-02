# Chrupio Companion (Chrome extension)

Tells the Chrupio macOS app when you are in a browser meeting and who is in it.
Supports Google Meet, Microsoft Teams (web), Slack huddles and the Zoom web client in Chrome.
Plain JavaScript, Manifest V3, no build step.

## Install

The extension is installed from the app: setup step 2 or Settings > Meetings. There is no separate download.
Chrupio carries the extension inside it and writes it to `~/Documents/Chrupio/Chrome Extension` at every launch.

1. Open Chrupio once, so the folder exists.
2. Open `chrome://extensions` in Chrome and turn on **Developer mode** (top right).
3. Click **Load unpacked**, press Cmd+Shift+G and select `~/Documents/Chrupio/Chrome Extension`.
   For development, select this `extension/` folder instead.
4. Pin the extension and click its icon. The popup shows "Connected to Chrupio" once the app has accepted
   a request from the extension; see [Popup states](#popup-states) for the other messages.
5. Reload any Meet / Teams / Slack tabs that were already open, so the content
   scripts are injected.

The folder must stay in `Documents/Chrupio`, because Chrome loads the extension from it every time. Chrupio
rewrites it at every launch, so a folder deleted by accident is repaired by reopening Chrupio (then click the
reload icon on the extension card). After an app update, click the reload icon too.

Folders from earlier versions: `~/Library/Application Support/Chrupio/ChromeExtension` is still updated, so an
extension loaded from there keeps working. `~/Desktop/Chrupio Chrome Extension` is never updated; remove that
extension and load the one in Documents.

After editing files, click the reload icon on the extension card, then reload the meeting tabs.

## Popup states

`GET /health` needs no token, so it only shows that the app is running. The popup shows "Connected" only
after the worker sent an authorized request and the app accepted it (the popup asks the worker for one with
a `checkAuth` message when it opens). The logic is `connectionState` in `lib/policy.js`.

| Popup text | Meaning |
| --- | --- |
| Checking app… | Waiting for `/health` or for the authorized request |
| Connected to Chrupio | The app is running and accepted the extension's token |
| Chrupio app not running | `/health` did not answer twice in a row |
| Open Chrupio once, then reload this extension | The native messaging host gave no token: the app has never run on this Mac, or is older than extension 1.1.0 |
| Chrupio did not accept this extension: quit and reopen Chrupio | The app answered 401 to the host's token |
| Chrupio refused this extension: reload it in chrome://extensions | `/health` answered 403 |

## What it sends

The service worker POSTs JSON to `http://127.0.0.1:47811/v1/event`:

- Every ~1 s per tab that is in a call, and immediately on change (tabs not in a call send nothing):
  `{"type":"meeting","platform":"meet|teams|slack|zoom","tabId":1,"url":"…","title":"…"|null,"inMeeting":true,"participants":["…"],"activeSpeakers":["…"],"selfName":"…"|null,"limitedView":false,"ts":1700000000000}`
- When a tab that was in a meeting leaves it, navigates away or closes:
  `{"type":"ended","platform":"meet","tabId":1,"ts":1700000000000}`

`participants` is everyone seen in the call so far, not only the people on screen at that moment: a paged
grid or a bar with three avatars and "+9" does not shrink it. The worker keeps the list per call
(`accumulate` in `lib/policy.js`) and starts from nobody at the next call. The only people taken out are
those Slack announces as having left the huddle; the other platforms give no such signal.

`limitedView` is `true` while the call is running but the page offers only a weak source of names and
speakers. Today that is one case: a Slack huddle read from the client tab's bottom bar and channel header
alone, with no huddle window or full-screen huddle view open (no tile grid, no captions, no people list).
It is always `false` on Meet, Teams and Zoom. See [Slack huddles](#slack-huddles-keep-the-huddle-window-open).

Every event also carries `"extensionVersion":"0.4.6"`. Separately, when the worker starts and on each
30 s sweep alarm, it POSTs `{"extensionVersion":"0.4.6"}` to `/v1/hello` so the app shows the extension
as connected while no call is open. A hello never starts a recording.

Every POST carries `Authorization: Bearer <token>`; the app answers 401 without it. The worker gets the token
with `chrome.runtime.sendNativeMessage('com.chrupio.host', {kind: 'token'})`, which starts the app's bundled
`chrupio-mcp` as a native messaging host (the app registers it at launch), and keeps it in
`chrome.storage.session`. Requests that overlap wait for the same read of that copy and share one call to the host. On a 401 it asks the host once more and retries once. While the host gives no
token (the app has never run on this Mac, or is a version from before extension 1.1.0) nothing is sent, the host is asked again
at most every 15 s, and the popup shows "Open Chrupio once, then reload this extension". The logic is in
`lib/auth.js`.

The popup calls `GET http://127.0.0.1:47811/health` and expects `{"ok":true}`; that alone never shows as connected (see Popup states).
If the app is not reachable, the worker logs one `console.debug` line and backs off
(3 s doubling to 15 s) before the next heartbeat attempt, so Chrome's own
`ERR_CONNECTION_REFUSED` lines stay rare. `ended` and hello pings respect it too.

At most every 30 s in a call, a `meeting` event also carries a `probe` object (< 4 KB) describing the
participant tiles found and their attribute-mutation counts, for selector tuning; its shape is documented
at the top of `content/common.js`.

Active speakers come from explicit markers (speaking attributes, aria-labels, classes) first; when none
match, a generic detector counts attribute mutations inside each participant tile over 1.5 s and picks
the tile whose voice-level animation is clearly busier than the rest.

Heartbeat timing: the content script checks every 250 ms, scrapes at most once a second (or at once when
the generic detector sees the speaker set change), and messages the worker every 1 s
while in a call (every 30 s otherwise). Each message wakes the MV3 worker and resets its
idle timer; `chrome.alarms` (30 s minimum) drives the dead-tab sweep and the hello ping.

## Slack huddles: keep the huddle window open

Slack shows a huddle in the huddle window (or the full-screen huddle view) and, much smaller, in the bar at
the bottom of the client tab. The window has one tile per person with a name and a speaking marker, the
captions and the people list. The bar has a few avatars without names and a "+N" counter.

Closing the huddle window does not end the huddle, and the extension keeps reporting the call from the
client tab, with `limitedView: true`. What is lost while the window is closed:

- New people. Someone who joins is named only if their avatar is one of the few on the bar and Slack has
  shown their name somewhere in this browser before (a message, a mention, an earlier huddle tile).
- Who is speaking. The bar has no speaking marker; the extension can only guess from an avatar that keeps
  changing, and only for avatars it can name. Expect few or no speaker events.

What is kept: everyone the window showed before it was closed stays in `participants`, and the names read
off its tiles are stored with their Slack member ids (`slackUsers2` in `chrome.storage.local`), so the
client tab can still name those people's avatars on the bar.

To get names and speakers back, reopen the huddle window: click the huddle in the bar at the bottom of
the Slack sidebar and open it in its window. `limitedView` goes back to `false` within a second.

## Layout

| File | Role |
| --- | --- |
| `manifest.json` | MV3 manifest, host permissions for the app and the meeting origins |
| `lib/policy.js` | Pure logic (platform/meeting key, post decision, backoff, merging the huddle window's relay, the per-call participant list, the popup's connection state), shared with tests |
| `lib/auth.js` | The token: session copy, native messaging host, retry on 401 |
| `background.js` | Service worker: per-tab state (in `chrome.storage.session`), heartbeat and `ended` logic, tab close/navigation handling, 30 s alarm sweep for dead tabs |
| `content/common.js` | Name cleaning, junk filter, dedup, aria-label parsing, the mutation-rate speaking detector, and the reporter loop |
| `content/meet.js`, `content/teams.js`, `content/slack.js`, `content/zoom.js` | Per-platform detection of in-call state, participants, active speakers, self name, title |
| `popup.html`, `popup.js` | Connection status and the current meeting |
| `tests/*.test.mjs` | Node tests for `content/common.js`, `lib/policy.js`, `lib/auth.js`, the popup, the Slack/Zoom label parsers, and `background.js` run against a fake `chrome` (`background.test.mjs`) |

## Tests

```sh
cd extension
node --test tests/
```

## Notes

- Participant names come from what the page renders. Meet and Teams only render
  tiles for people on screen; open the People / Participants panel to get the full list.
- Active-speaker detection is best effort and depends on markup the platforms change without notice.
- The extension requests no `tabs` permission. A tracked tab whose URL becomes unreadable is treated as having left the meeting site.
