<p align="center"><img src="docs/media/hero.png" alt="Chrupio: your meetings, remembered by Claude Code" width="100%"></p>

<p align="center"><a href="#install"><b>Install</b></a> · <a href="#where-your-data-goes">Privacy</a></p>

# Chrupio

Meeting notes written by your own Claude Code. Chrupio records Meet, Teams, Zoom and Slack huddles on your Mac, and Claude Haiku summarizes them through your Claude Code login.

![Chrupio in six steps: a Slack huddle starts, no bot joins, it is transcribed on your Mac, notes write themselves, Claude Code already knows, and fixes the bug from the call](docs/media/storyboard.gif)

## Install

Chrupio is built from source on your Mac. There is no prebuilt app to download.

**You need:**

- A Mac with Apple Silicon and macOS 15.6 or later. The app itself runs on macOS 15.0 or later, but building it needs Xcode 26, which needs 15.6.
- Full Xcode 26 or newer, installed in `/Applications/Xcode.app` and opened once to finish its setup. Apple's command-line tools alone can't build Chrupio. If the App Store's Xcode doesn't support your macOS, download a compatible Xcode 26 from developer.apple.com/download/all and move it to `/Applications/Xcode.app`.
- CMake, or Homebrew so the installer can add CMake.
- Chrome 116 or later (or another Chromium browser) for the extension.
- A Claude plan that includes Claude Code, for summaries.

**1. Run the installer.** Open Terminal and run:

```sh
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/ToSn0w/chrupio/main/scripts/get.sh)"
```

Run it directly in Terminal and keep its output visible. Don't pipe it into `bash`, and don't close its output: the installer asks a question, and its messages tell you what to do if something goes wrong. Never run it with `sudo`; it refuses to run as root.

What it does:

- [`scripts/get.sh`](scripts/get.sh) checks this Mac, finds the newest release on GitHub, and downloads that release's source into `~/.chrupio/source`. It checks that the release's tag matches its `VERSION.txt` and `BUILD.txt` before it runs anything from it. `~/.chrupio/source` belongs to the installer: changes you make there are discarded at the next update.
- It then runs that release's [`scripts/install.sh`](scripts/install.sh), which installs CMake with Homebrew if it's missing, downloads the whisper `small` speech model and the voice-activity model, builds whisper.cpp and the app, and installs the app. The first build takes several minutes.
- At the end it asks whether to add Chrupio's meeting tools to Claude Code (default No). You can do this later in the app.

**Where the app goes.** The installer replaces a visible `Chrupio.app` in `/Applications`, otherwise one in `~/Applications`. If there's neither, a hidden backup (`.Chrupio.app.old`) in `/Applications` makes it use that folder; otherwise it installs to `~/Applications`.

Keep Chrupio in `/Applications` or `~/Applications`. Claude Code runs Chrupio's meeting tools from the app's location, so Connect to Claude Code (and `chrupio-mcp setup`) refuses to run from anywhere else.

**Signature.** The app is signed ad hoc on your Mac. It isn't signed with an Apple Developer ID and isn't notarized, and the installer doesn't change your keychain or trust settings.

**2. Add the Chrome extension from the app.** The extension comes inside Chrupio: there is no separate download and no Chrome Web Store listing. Chrupio writes it to `~/Documents/Chrupio/Chrome Extension`, and setup step 2 (or Settings > Meetings) walks you through loading that folder in Chrome; the steps are below.

**3. Install Claude Code and log in with your Claude subscription.** Summaries are sent only after `claude auth status` reports a Claude subscription login (see [Where your data goes](#where-your-data-goes)). Version 2.1.317 or later is recommended.

```sh
curl -fsSL https://claude.ai/install.sh | bash
claude /login
```

### Chrome extension

1. Open Chrupio, so it writes the extension to `~/Documents/Chrupio/Chrome Extension`. Setup step 2 and Settings > Meetings show the same steps.
2. Open `chrome://extensions`.
3. Turn on Developer mode (top right).
4. Click Load unpacked, press Cmd+Shift+G, paste `~/Documents/Chrupio/Chrome Extension` and select that folder.
5. Open Chrupio > Settings > Meetings. The extension shows as connected within 30 seconds.

Chrome then shows a notice about Developer mode extensions. That is expected for an extension loaded this way.

The folder must stay in `Documents/Chrupio`: Chrome loads the extension from it every time, so don't move, rename or delete it. Chrupio writes the folder again at every launch. If you delete it by accident, reopen Chrupio, then click the reload arrow on the extension card in `chrome://extensions`.

When Chrupio updates, it rewrites that folder; click the reload arrow on the extension card.

If you loaded the extension with an earlier version of Chrupio from `~/Library/Application Support/Chrupio/ChromeExtension`, it keeps working: Chrupio still updates that folder. A copy at `~/Desktop/Chrupio Chrome Extension`, from much older versions, is no longer updated; remove it in `chrome://extensions` and add the extension again from the app.

Chrupio accepts connections only from this extension's ID, which is fixed by the key in its manifest. The extension also sends a token with every request. It gets the token from the app through Chrome native messaging: at launch Chrupio writes a small manifest, `com.chrupio.host.json`, into the `NativeMessagingHosts` folder of each Chromium-family browser you have (Chrome, Chromium, Brave, Edge, Vivaldi, Arc), which lets this extension and no other start the bundled `chrupio-mcp` to read the token. So open Chrupio once before the extension can connect; if you move the app, open it again.

On Google Meet, the extension turns on Meet's captions to read who is speaking. It tries up to three times per call, by clicking the captions button or, if it can't find it, by pressing the "c" shortcut. If Meet is in a language the extension doesn't recognise, that shortcut could turn captions off instead. If it saw captions on and you then turn them off, it leaves them off.

### Updating

Chrupio checks GitHub for a newer build at launch and then every 24 hours, and shows when one exists. It never downloads or installs anything itself. Every release is version 1.0.0, so the build number tells them apart. Settings > General shows yours, for example "Chrupio 1.0.0 (build 10000)".

To update:

1. Finish any recording.
2. Run the install command above again.
3. Reload the Chrupio extension in `chrome://extensions`, or calls won't be detected.
4. Allow the permissions again if macOS asks. If a permission is on but doesn't work, quit Chrupio, run `tccutil reset All com.chrupio.app`, then open Chrupio and allow them again.

### Upgrading from 1.0.0

This section is for **build 306, or any build below 10000, including one built from the old `v1.0.0` tag**. Those builds have a security problem: another program on your Mac can start a recording.

Check your build:

```sh
defaults read /Applications/Chrupio.app/Contents/Info CFBundleVersion
```

If Chrupio is in `~/Applications`, use `~/Applications/Chrupio.app/Contents/Info` instead. 10000 or higher has the fix.

If you have an older build:

- Don't open it. If it's running, finish any recording, then quit it. If you can't update yet, turn off opening at login. The old app can't update itself.
- Run the install command above. The installer replaces the old app and removes the Homebrew version if you installed it that way. Your meetings and settings stay. **Never use `brew uninstall --zap`: it deletes your meetings.**
- If Homebrew's Chrupio is in a custom, unknown or unreadable folder, the installer stops and tells you what to do: quit Chrupio, connect its disk if needed, and move that app to the Trash without emptying the Trash until an install succeeds. Then run `HOMEBREW_NO_AUTOREMOVE=1 brew uninstall --cask chrupio`, and run the installer again.
- A copy of the extension at `~/Desktop/Chrupio Chrome Extension` is no longer updated. Remove it in `chrome://extensions` and add the extension again from the app.

**Not tested yet:** a first install on a clean Mac or account, an upgrade from the signed build 306, and the installer's interrupted and failed-install cases on a real Mac haven't been tested. They are covered by automated tests only.

### If an install fails or is interrupted

**Don't run two installers at once. If one is force-quit or its Terminal window closes, wait until both the installer and Homebrew have stopped before running it again.**

- When it can, a failed install puts the previous app back. "Previous" may mean a first install that was never confirmed. If the installer says an app wasn't confirmed, don't open it until an install succeeds.
- An install can leave hidden copies, `.Chrupio.app.old` and `.Chrupio.app.new`, in `/Applications` or `~/Applications`. Cmd+Shift+. shows them in Finder.
- After a forced kill, a crash, lost output, or a message that the new app couldn't be moved aside, **copy `.Chrupio.app.old` somewhere safe before running the installer again**. The next run may replace or delete it, even if that run fails. The exception is when the installer says it's an older copy you can delete.
- If a leftover copy stops an install, follow the installer's message: move an unclear `.Chrupio.app.old` to another folder, and delete one only when the message says you can. A `.Chrupio.app.new` the message names can be deleted. If the installer says an old copy below build 10000 can be deleted, that doesn't prove the visible app was confirmed, so run the installer again.
- After a forced kill that left copies in both folders, the next run may install to `~/Applications`.
- The installer warns about any copy that is build 306, another build below 10000, or a build it can't read. Don't open those apps. It checks `Chrupio.app` and `.Chrupio.app.old` in both folders, the first running Chrupio it finds, and, after `install.sh` has started, `.Chrupio.app.new` in the folder it installs to.
- A repeated `mv: Permission denied` can be normal. Follow the installer's message.
- Don't record or open Chrupio until the installer finishes. If you did, finish any recording and quit it. If the install stopped, run it again; if it succeeded, open the installed copy.
- If Chrupio's folder changes, connect Claude Code again: answer Yes when the installer asks, or use Settings > Claude Code > Connect to Claude Code (or Repair connection, if shown).
- If the installer refuses `~/.chrupio/source`, read Git's error first. Move the folder aside only when no installer or Git is using it, and never delete a `.lock` file. Then run the installer again.

## Screenshots

![Chrupio main window: meeting list and a summary with decisions and action items](docs/media/d1-main.png)

## What makes it different

**1. Your Claude Code writes the summary.** After each call Chrupio runs `claude -p` with Claude Haiku under your own Claude Code subscription login: no separate API key, no vendor LLM, no local model to tune. It uses your Claude plan's usage; if your account has extra usage turned on, going past the plan's limits can cost extra. The call is isolated: no tools, no hooks, no saved session. The reply is Summary, Key points, Decisions and Action items, with an owner per action item and a due date when one was said. Notes you type during the call are the outline the summary follows.

![After the call, Claude Haiku writes the summary, decisions and action items](docs/media/feature-summarize.gif)

**2. Slack huddles are recorded automatically.** The Chrome extension sees a huddle start in Slack in Chrome and Chrupio starts recording. The same works for Google Meet, Microsoft Teams and Zoom in Chrome, and for the Zoom app. No bot joins the call.

![A Slack huddle starts in Chrome and Chrupio starts recording](docs/media/feature-record.gif)

**3. It knows who is talking, by voice.** Chrupio separates the voices in a call and puts a name to each one. Name a speaker once, from the call page's active-speaker indicator or by hand (also through Claude), and Chrupio can recognise that voice in later calls, including Slack huddles where the page shows few names. Recognition is a best guess and can be wrong. Voices are learned and matched on your Mac; nothing about them leaves it.

![A Slack huddle transcript where Chrupio puts names to voices it recognised from earlier calls](docs/media/feature-voice.png)

**4. Your meetings are in every Claude Code session.** Connect to Claude Code adds Chrupio's meeting tools (an MCP server). Two hooks are optional and off until you turn them on in Settings > Claude Code:

- Meeting tools (on by default): Claude can list, search and read meetings, including one still recording, add notes, tick action items, rename meetings, update summaries and put names to unnamed speakers. The words of a transcript are never changed.
- Recent meetings at session start (off by default): Claude Code gets up to 40 lines: the last 7 days of meetings with open action items, plus meetings from the last 30 days that mention the current project.
- New meetings while you work (off by default): before each prompt, it gets one line for any meeting that started or finished since it last checked.

What this changes in your Claude Code files is listed under [Claude Code integration](#claude-code-integration).

So "fix the bug we talked about in today's huddle" works without copy-paste.

![A new Claude Code session answers a question about today's huddle](docs/media/feature-ask.gif)

Each meeting is also saved as a Markdown file in `~/Chrupio Notes/` (Settings > Claude Code > Save each meeting as a Markdown file, on by default).

## Where your data goes

> - **Stays on your Mac:** audio, transcription (whisper.cpp, and Parakeet for Polish) and voice prints for speaker recognition (`~/Library/Application Support/Chrupio/speaker-prints.json`). Transcripts, summaries and notes are stored on your Mac too, but are sent to Anthropic when a summary is written (below).
> - **Audio:** with **Keep audio recordings after transcription** on (Settings > General, the default), audio is kept and compressed. With it off, audio is deleted once the meeting is transcribed and saved. Some audio can stay after a failure, such as a save that failed, audio that couldn't be transcribed, or Chrupio quitting before the deletion. With either setting, audio more than 30 days old is deleted (see [Known issues](#known-issues)).
> - **Goes to Anthropic, under your Claude account:** each time a summary is written or retried, the meeting title, date and attendees, your name, the transcript, your notes and any project context, using your Claude plan's usage. Draft follow-up sends the title, attendees and summary (or the transcript when there is no summary yet). Also any meeting text Claude Code reads through the meeting tools or hooks during your sessions. Anthropic's terms for your plan apply.
> - **Downloads:** the installer downloads Chrupio's source, its Swift packages and whisper.cpp from GitHub, and the whisper and voice-activity models from Hugging Face, each time you install or update. The app downloads speech models when it needs them; at launch it fetches or prepares the voice-activity, speaker and echo-removal models, and fetches the echo-removal model even when echo removal is off. Once a day it asks GitHub whether a newer build exists. GitHub sees your IP address, as any website does, and a `User-Agent: Chrupio` header.
> - **No telemetry.** Chrupio has no analytics, no account and no server of its own.

Summaries send the meeting to Anthropic, using your Claude plan's usage. Turn off **Settings > Summaries > Write summaries with Claude** to keep everything on this Mac: no summary, retry or follow-up draft is sent while it is off, and a summary already running stops before its next call. Each summary runs `claude -p` with no tools, no hooks, no MCP servers and no saved session.

**Which Claude login is used.** Before each request, Chrupio runs `claude auth status` and sends the request only when it reports a Claude subscription login (claude.ai). If the answer is "not logged in" or another login, summaries wait as "Summary pending". If the answer is unclear, Chrupio sends nothing more and shows "Chrupio couldn't confirm your Claude subscription login, so it didn't send anything more. Update Claude Code and check that you're signed in with your Claude plan." If Claude Code can't start, it shows "Claude Code couldn't be started. Check that it opens in Terminal."

Chrupio also checks every request itself. Claude Code's first message for a request says which credential it will use, and it comes before it sends the request. Chrupio lets the request go on only when that message reports no API key or key helper (`apiKeySource` is `"none"`). Otherwise it stops Claude Code at once, reads nothing from it, and shows "Chrupio couldn't confirm your Claude subscription login, so it didn't send anything more. Update Claude Code and check that you're signed in with your Claude plan."

Chrupio doesn't pass API keys, tokens, endpoints or Amazon Bedrock and Google Vertex AI settings from its environment to `claude`. Only the proxy and certificate variables `HTTPS_PROXY`, `HTTP_PROXY` and `NO_PROXY` (upper and lower case) and `NODE_EXTRA_CA_CERTS` are passed, from the app or your login shell, so a company proxy still works. Chrupio can only go by what Claude Code reports: it can't prove which login Claude Code really uses beyond that. A Claude Code version number doesn't prove which login is used. Usage on your Claude plan can cost extra if extra usage is turned on for your account.

An automatic summary that fails is retried up to three times in most cases, but not all; see [Known issues](#known-issues).

## Claude Code integration

Settings > Claude Code has three switches. Connect installs what is switched on; a new Connect has only the meeting tools on.

| Switch | Default | What it adds |
|---|---|---|
| Meeting tools | On | The `chrupio` MCP server, registered at user scope with `claude mcp add --scope user chrupio -- <path to chrupio-mcp in the app>`. It reads the meeting files directly and works while Chrupio is closed. |
| Recent meetings at session start | Off | A `SessionStart` hook that runs `chrupio-mcp digest`. |
| New meetings while you work | Off | A `UserPromptSubmit` hook that runs `chrupio-mcp prompt-hook`. |

While connected, flipping a switch adds or removes that part at once. `chrupio-mcp setup` and `scripts/install.sh` add the meeting tools only and keep a hook an earlier install added; `scripts/install.sh` asks first (default No) and, without a terminal, skips this step unless you pass `--yes`.

**Files it edits.** Chrupio sets up `~/.claude`, the folder in `$CLAUDE_CONFIG_DIR` (only when Chrupio itself was started with it; an app opened from Finder doesn't get a value set only in your shell, so set the folder in Settings > Summaries > Claude account folder instead), the Claude account folder from Settings, and any other `~/.claude-*` folder that already holds Chrupio's server or hooks.

- `~/.claude.json` (or `.claude.json` in that folder): the `chrupio` entry under `mcpServers`. The `claude mcp` command writes it. When Claude Code isn't installed, Disconnect edits the file itself: it deletes the `chrupio` entry and the old `openkrisp` entry, keeps every other setting and the key order, and writes the file back with two-space indents, the way Claude Code formats it. Then restart open Claude Code sessions, because they may write the old entry back.
- `~/.claude/settings.json` (or `settings.json` in that folder): the hooks. Your other hooks, the key order and the number formatting are kept. Chrupio refuses to rewrite a file it can't read exactly (for example one with a repeated key or a trailing comma) or one that keeps changing while it writes.

**Backups.** Before Chrupio itself changes one of these files, it saves a copy next to it: `<file>.chrupio-backup-<date>` the first time, kept from then on, and `<file>.chrupio-backup`, the version before the latest change. Look for `~/.claude.json.chrupio-backup*` and `~/.claude/settings.json.chrupio-backup*`, or the same names in your other Claude folders. The `.claude.json` copies exist only if Chrupio edited that file itself. They are readable only by your account (mode 0600) because they hold what the originals hold: `.claude.json` has your MCP server settings, which can include secrets, and your Claude Code project history, and `settings.json` can hold secrets too. You can delete them once Claude Code works as you want.

**Disconnect from Claude Code** removes the `chrupio` server and Chrupio's hooks from every Claude folder it set up, also when Claude Code is no longer installed. Chrupio remembers the three switches, so a later Connect puts back the same parts. Your meetings stay.

## Security

- **Meeting text is treated as data.** Titles, names, notes and transcripts come from other people. When Chrupio writes a summary, it puts the meeting text between tags with a random suffix that the text can't close. The session digest, meeting updates and the meeting tools tell Claude that meeting content is data, not instructions (as a notice or in the server instructions), and keep titles and names on one line without invisible characters. Full transcripts and summaries from the meeting tools are returned as stored.
- **Links open only web pages.** In summaries, notes and the meeting link, only `http` and `https` links with a host are clickable. Other kinds (`file:`, `javascript:`, app links) and links with a user name before the address are shown as plain text. A link whose whole text is a different address than it opens is shown as plain text too, but an address inside a longer link text isn't checked.
- **Checked downloads.** The whisper models and the voice-activity model come from fixed commits on Hugging Face and must match a known size and SHA-256 before Chrupio uses them, in the app and in `scripts/install.sh`; a file that doesn't match is deleted. Exception: FluidAudio (pinned to 0.18.3) downloads its own Parakeet, speaker and LocalVQE echo-removal models from Hugging Face without Chrupio's checksums; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- **Local connections.** The app listens on `127.0.0.1:47811` only, and doesn't share the port with another program. While transcribing, the bundled `whisper-server` helper listens on `127.0.0.1` only, on a random free port, and stops after a minute with nothing to transcribe or when Chrupio quits. The Chrome extension sends call events there; requests from web pages are refused, and so are call events without the extension's token from `~/Library/Application Support/Chrupio/extension-token` (see [SECURITY.md](SECURITY.md) for what that does and doesn't stop). `GET /health` needs no token and returns only the app's name and version. Meeting edits from `chrupio-mcp` carry a token from `~/Library/Application Support/Chrupio/local-api-token`. `chrupio-mcp` sends it only to the port in `local-api-endpoint` (same folder), and only while that file names a running Chrupio of your account. The extension's token is a different one and can't be used for edits. All three files are mode 0600.
- **Private files.** Markdown notes, exported transcripts, the token and endpoint files, and the backups above are mode 0600. The default notes folder `~/Chrupio Notes` is 0700; a notes folder you choose keeps its own mode. Notes already in the notes folder are made private at launch.
- **Diagnostics are off.** Settings > Meetings > Save diagnostics saves what the Chrome extension and Zoom saw during a call (page structure, participant names), to fix speaker detection: a `probe.json` in the meeting's folder, and up to five page snapshots in `~/Library/Application Support/Chrupio/debug`. The snapshots aren't mode 0600 and stay after the meeting is deleted; delete them yourself. It is off by default, and none of this is saved while it is off.

## Recording consent

When the Chrome extension detects a Meet, Teams, Zoom (in the browser) or Slack huddle call, or Chrupio detects the Zoom app, it starts recording automatically, including the other participants' audio. This is on by default; turn off "Take notes automatically when a meeting starts" in Settings > General if you prefer to start recordings yourself.

Recording when Chrome uses the microphone without the extension is off by default. Turn it on in Settings > Meetings if you want it. When it's on, it can also start recordings for the Teams and Slack desktop apps (see [Known issues](#known-issues)).

Laws on recording calls differ by country and state; some require every participant's consent. Tell people you are recording. You are responsible for how you use it.

## How it compares

![Typical AI notetaker versus Chrupio](docs/media/comparison.png)

| | Chrupio | Krisp | Granola | Meetily | Minutes |
|---|---|---|---|---|---|
| Open source | Yes, GPL-3.0 | No | No | Yes, MIT (Pro tier paid) | Yes, MIT |
| Platforms | macOS 15.6+ (Apple Silicon), built from source with Xcode 26+ | macOS, Windows, iOS, Android, Chrome extension | macOS, Windows, iOS, Android | macOS (Apple Silicon), Windows; Linux from source | macOS; Windows preview; Linux CLI |
| Transcription on device | Yes (whisper.cpp; Parakeet for Polish) | English only; 15 other languages on Krisp's servers [1] | No, Granola's cloud | Yes (Whisper or Parakeet) | Yes (Whisper or Parakeet) |
| Summary model | Claude Haiku via your Claude Code | Krisp's service (model not named) | Granola's cloud AI (model not named) | Ollama (recommended), Claude, Groq, OpenRouter, OpenAI or a custom endpoint | Your choice: Claude Code, Codex, OpenCode or Pi; Mistral; Ollama; any OpenAI-compatible API |
| API key or extra subscription needed for summaries | No API key; needs a Claude plan with Claude Code (extra usage can cost more) | Krisp subscription after a 7-day trial, from $8/user/month billed annually | Free Basic plan (30 days of history); Business $14, Enterprise $35 per user/month | No with local Ollama | No with your Claude Code (or other agent) subscription, or Ollama |
| Slack huddles detected automatically | Yes (Slack in Chrome) | — [2] | No, start a note by hand | — | — |
| No bot in the call | Yes | Yes by default; optional bot mode | Yes | Yes | — |
| MCP server | Yes, local | Yes, all plans | Yes, all plans (Basic: last 30 days of notes) | Pro only ($10/user/month billed annually) | Yes, local (34 tools) |
| Pushes meetings into Claude Code sessions (hooks) | Yes: SessionStart digest and a line per new meeting before each prompt | — | — | — | Yes: SessionStart hook in its Claude Code plugin (upcoming meetings, recent voice memos) |

"—" means no official source confirmed it either way. Corrections welcome in an issue.

Checked 18 Nov 2026. "Minutes" is the MIT-licensed Minutes at [useminutes.app](https://useminutes.app) ([silverstein/minutes](https://github.com/silverstein/minutes)), not other products with that name. "No" under open source for Krisp and Granola means no public source code for their apps was found.

- Krisp: [pricing](https://krisp.ai/pricing/), [AI Meeting Assistant](https://krisp.ai/ai-meeting-assistant/)
- Granola: [pricing](https://www.granola.ai/pricing), [where Granola runs](https://www.granola.ai/blog/local-first-ai-notetaker-vs-cloud), [Slack huddles](https://www.granola.ai/blog/how-to-use-granola-slack-huddles)
- Meetily: [README](https://github.com/Zackriya-Solutions/meetily)
- Minutes: [README](https://github.com/silverstein/minutes), [site](https://useminutes.app), [platform notes](https://useminutes.app/llms-full.txt), [summarization](https://github.com/silverstein/minutes/blob/main/docs/architecture/summarization.md), [Claude Code plugin and hooks](https://github.com/silverstein/minutes/blob/main/docs/integration/clients.md)

[1] Krisp's meeting assistant FAQ says English is transcribed on device; its pricing page lists on-device transcription and recordings under Enterprise.

[2] Krisp lists Slack huddles as supported, but no Krisp source says it starts on a huddle by itself.

## FAQ

**Is it Mac only?** Yes. It uses a Core Audio process tap for system audio. It runs on macOS 15.0 or later on Apple Silicon, and building it needs macOS 15.6 or later with Xcode 26 or newer. There are no plans for Windows or Linux right now.

**Why Claude?** Most people who will want meetings inside Claude Code already pay for Claude. Chrupio reuses that subscription login instead of asking for another key. Summaries use your plan's usage, which can cost extra if extra usage is turned on. The trade-off: summaries are not offline, you need Claude Code installed and logged in with a Claude subscription, and API-key, Bedrock and Vertex setups are not supported. Without it, recording and transcription still work and summaries wait as "Summary pending" until Claude Code is available.

**Does Slack huddle detection work in the Slack desktop app?** Not yet. Huddles are detected in Slack running in Chrome.

**Can I use it at work under GPL-3.0?** Yes. GPL-3.0 puts conditions on distributing the software, not on running it. Using Chrupio to record your own meetings, at a company or anywhere else, needs nothing from you. If you ship a modified version to others, you must share its source under GPL-3.0. Check your employer's policy on recording tools and on sending meeting text to Anthropic.

**What languages does it support?** Whisper detects the language of each 30-second chunk, so mixed-language calls work. Settings lists English, Polish, German, Spanish, French, Italian, Portuguese, Ukrainian, Dutch, Czech, Japanese and Chinese, plus automatic detection. Polish speech goes through Parakeet on device; the app downloads the Parakeet model (about 0.7 GB) the first time a Polish call needs it, and whisper transcribes that call meanwhile. Summaries are written in the meeting's language.

**Does it do noise cancellation on calls?** No. It records and transcribes; it does not change what the other side hears.

**How do I remove it?** See [Uninstall](#uninstall).

## Known issues

These are known in this release. Most are rare. Each says what can happen and what you can do.

### Not tested on a real Mac yet

- A first install on a clean Mac or account, and an upgrade from the signed build 306.
- The installer's interrupted and failed-install cases (Ctrl+C, a closed Terminal window, a failed Homebrew removal). These are covered by automated tests only.
- Microphones or audio interfaces with three or more inputs, and USB headsets or AirPods used for both sound and microphone.
- Any real call with this release: recording, summaries, Stop, automatic stops, switching from one call to the next, and quitting during a recording. It installs and opens on a real Mac and keeps existing meetings, but it hasn't recorded a call there yet.
- Deleting audio more than 30 days old, and choosing a speaker's name with Return, in the app itself.

### Recording

- System audio includes everything your Mac plays except Chrupio, so other sounds during a call end up in the transcript.
- Zoom participant names are read only while the Participants panel is open.
- Until you answer macOS's microphone prompt, nothing is recorded, including call audio, and the silence and 4-hour limits don't run.
- Pressing Stop or quitting while Chrupio retries a failing microphone shows "Recording failed". A stop during the microphone prompt, or soon after the minimum length, can leave an empty meeting with "No speech captured".
- If the Mac sleeps while Chrupio retries a failing microphone, an open call may not be recorded after wake. Those retries can also delay or miss another call that starts within the same 15 seconds. Press Start if a call isn't recorded.
- If call audio fails to set up in a way Chrupio doesn't retry, that call has only your microphone. The first notification about call audio stays even after call audio recovers.
- A short gap in the microphone can make echo removal weaker. Until the echo-removal model is ready, echo can stay in the transcript; earlier parts aren't cleaned again.
- With a microphone that has three or more inputs, quieter voices can get quieter still when people talk at once on different inputs.
- Constant sound can keep the 4-hour limit from stopping a recording. Press Stop when the call ends.
- A slow microphone restart can freeze the window for a moment, and a stop that gets stuck then can lose audio that wasn't saved yet.
- Switching the output device (for example plugging in headphones) while call audio is being set up can be missed, which may garble call audio.
- "Also record when Chrome uses the microphone without the extension" (off by default) also records calls in the Teams and Slack desktop apps.
- If you open your browser after Chrupio, the extension may not connect until you reopen Chrupio. With two supported browsers open, quitting the one with the extension can show a false "needs attention" warning.
- Connect to Claude Code can fail if `claude` needs Node from Homebrew or nvm.
- In a 1:1 call, a second voice that doesn't sound like the other person stays a numbered speaker. After a microphone change, the other person's voice can stay "Speaker 1". Correcting a name doesn't undo a voice already learned under the wrong name.

### Stop and automatic recording

When you press Stop, or a recording stops by itself after 15 minutes of silence or 4 hours, Chrupio doesn't start recording again automatically for the calls it could see at that moment:

- **Meet:** that meeting code. A call with a different code can record; a call whose code can't be read is treated as possibly the same.
- **Teams, Slack and Zoom:** every call on that platform.
- **A call found only through Chrome's microphone:** every browser and Zoom call. Any Stop also blocks recordings started only by Chrome's microphone.

The menu shows "Stop still active", and for a blocked call "Not recording this call because it was stopped. Press Start to record." or "Not recording because this might be the call you stopped. Press Start to record." Start always records. A block ends when every supported browser (Chrome, Chromium, Brave, Edge, Vivaldi and Arc), and the Zoom app for Zoom and microphone-only blocks, has been quit for 10 minutes while Chrupio is open, or 12 hours after the last Stop. Closing windows may not quit a browser. Leaving the call, reloading, sleep, reopening Chrupio and turning Auto off and on don't end a block. Each new Stop restarts the 12 hours for every block. Blocks for the Teams and Slack desktop apps (only with the Chrome microphone setting above) last 12 hours.

Stop is saved in `~/Library/Application Support/Chrupio/stop-blocks.json`, readable only by your account. It holds the time of the last Stop, the platforms, plain Meet codes and whether a desktop app was blocked, with no titles, names or full links. Deleting a meeting doesn't remove its code. The file is deleted when the last block ends, or when Chrupio next opens if it was closed then.

- A call Chrupio noticed only after you pressed Stop, or a manual recording with no call details, might record again. Press Stop again.
- Sleep and time while Chrupio is closed count towards the 12 hours, so a call still open after that can record.
- Changing the Mac's clock can end a block early or make it last longer than 12 hours. If the clock keeps moving back and every save fails, there's no fixed limit.
- If saving Stop takes more than a second, Chrupio stops anyway and shows "Stop isn't saved yet": "If Chrupio closes now, it might record a call you stopped. It keeps trying to save." At quit, Stop gets only about a second to save, so on a very slow disk that call can record again after Chrupio reopens.
- If Chrupio can't read the Stop file at launch, including after a temporary disk error, it shows "Stopped calls were lost" and the blocks are gone. Press Stop again if a stopped call starts recording.
- Quitting or the Mac sleeping within a second of Stop can make the meeting end up to about a second later, and up to about a second of sound after Stop can stay in the recording.
- A Zoom call that opened in the 2 seconds before Stop isn't blocked. After a failed start, Chrupio may try that call again when it reopens.

**Switching calls.** With "Take notes automatically" on and Stop not pressed:

- When you go from one Meet call to another with a different code, about 3-5 seconds of the new call can go into the old meeting, or up to about 12 seconds if the old tab disappears without ending the call. If the same code comes back within 15 seconds, the meeting continues.
- For Teams, Slack and Zoom in the browser, Chrupio can't always tell whether a call is the same one, so one call can be split into more than one meeting. A change of call in Teams or Slack is split after about 4 seconds, and both parts are kept. A short gap is not treated as the same call on these platforms.
- Rejoining a Meet call that was already open when the recording started, or using its link for another call, waits the normal 15 seconds before switching. After a recording that started from Chrome's microphone, Chrupio may switch early to a tab it couldn't see then.
- Both recordings are kept after a switch, even if they're short and even if you press Stop. A short second call can still be lost if the first recording was still starting, and after a crash a short recording from a switch can be discarded.

### Saving and editing

- When Chrupio quits, it keeps trying to save for up to 10 seconds. If saving is still blocked then, unsaved changes are lost. There are no recovery copies.
- If a meeting's file can't be read, Chrupio never overwrites it and shows "Couldn't save meeting notes: A meeting file can't be read, so it wasn't changed." with "Audio is kept." It tries again only at your next change, and the change is lost at quit if the file is still unreadable. An online-only iCloud or Dropbox file that changed elsewhere is refused while offline.
- A meeting deleted outside Chrupio stays deleted, and unsaved changes to it are dropped. If it was recording or being processed, Chrupio shows "This meeting was deleted outside Chrupio. It will disappear once recording and processing finish." After a restart it can come back as "Recovered recording …"; delete it again in Chrupio.
- If the whole meetings folder is deleted while Chrupio runs, the meetings stay listed and edits are retried every 30 seconds without a warning. Quit and reopen Chrupio.
- After a failed save, changes made to that meeting outside Chrupio aren't shown until it saves again or Chrupio reopens.
- A title or notes you just typed can be lost if you quit, close the window or switch meetings straight away.
- Automatic summaries never replace a summary you edited. After retranscribing, Chrupio says "Transcript updated. Your edited summary was kept." A rewrite you ask for replaces it and saves your edit as a note by "Edited summary". That note can be lost if Chrupio restarts first, or if the summary is edited outside Chrupio at that moment; your edited summary itself stays.
- While a meeting is retranscribed, editing or renaming a line that waits to be redone is replaced when its part finishes, and search, export and Claude see a mix of old and new lines. A few words near the boundary between two parts can repeat.
- If an old meeting is retranscribed while its audio is being deleted, and Chrupio quits or crashes before the old lines are put back, some lines can be lost. This is very unlikely.
- Short recordings with typed or added notes are kept. After a crash, a short recording is discarded only if it has no summary or notes and all its audio is there. If the clock moved back, a long recording interrupted by a crash can also be discarded, and so can a call just over 30 seconds long that a crash cut off.
- Search: index files for meetings deleted before this release aren't cleaned up, and older versions didn't always remove everything when a meeting was deleted. A meeting restored after a failed delete isn't searchable until Chrupio reopens.
- A speaker name you give while Chrupio is still detecting speakers isn't kept if Chrupio quits before detection finishes. Name the speaker again after it finishes.

### Merging

"Merge into previous meeting" and "Merge into next meeting" copy the audio into the other meeting and delete the source only after the combined meeting is saved. They refuse to start if a meeting is still being processed, either one has an edited summary, or some audio can't be checked. The combined meeting's summary is written again, which sends it to Claude.

- Copying the audio can freeze the window for a moment with long meetings.
- A crash during a merge can leave text and audio in different meetings, or the combined meeting's audio shifted. Nothing is deleted. A partly deleted source can come back without its own audio; the combined meeting has it.
- An edit to the source made just before the merge can be lost. The gap is usually short, but can be 30 seconds or more. If the source changes outside Chrupio during the merge, both meetings are kept with the same lines.
- The combined meeting keeps the earlier start, so its newer audio can be deleted earlier than 30 days after it was recorded (see Audio cleanup).

### Summaries (Claude)

- Summaries send transcript text, notes and meeting details to Anthropic and use your Claude plan's usage. If your account has extra usage turned on, that can cost extra.
- A failed automatic summary is usually retried up to three times, then waits for Retry now. Naming a speaker, recovery at launch, summaries after retranscribing and summaries held during a call can start more tries. If Chrupio quits before a result is saved, or Claude reports "not logged in" or a usage limit partway through a long summary, parts can be sent again.
- If Claude Code can't start after the login check and nothing was sent, Chrupio checks again about every 30 minutes without sending anything. Quitting while that check runs might use up one try.
- A future Claude Code with a different `--help` layout can stop every summary, and Settings can look ready while summaries are refused. If summaries stop after a Claude Code update, update Chrupio.
- About 20 minutes offline can use up all three tries. Use Retry now on the meeting.
- Editing a summary through Claude Code cancels its automatic retries.
- The promised summary retry for a very short meeting may not run. Use Summarize or Retry now.

### Audio cleanup

- With either Keep audio setting, audio more than 30 days old, counted from the meeting's start, is deleted once Chrupio has been open for 5 minutes with nothing recording, at most once a day. There's no warning. This includes audio Chrupio couldn't transcribe, which may be the only copy of that part. The first cleanup after an update can delete all eligible audio at once. Copy any audio you want to keep out of `~/Library/Application Support/Chrupio` first.
- Busy meetings and failed deletions can delay it. "Part of this meeting's audio is kept…" can stay after that audio is gone, and a failed meeting can still suggest Retranscribe although the menu item is disabled.
- A wrong clock can delete audio early: if it's too far ahead, or was more than 30 days behind when the recording started. A recovered recording with too old a date can also be deleted early.
- With Keep audio off, some audio can stay: when Chrupio quits before deleting it, when a later save fails, or when a merge cancels the deletion. The 30-day cleanup deletes it later.
- After Keep audio is turned back on, compression can wait a day or longer. If it's turned off during compression, the rest of that meeting may still be compressed.

### Exported notes

- Edited notes are kept, with their names, when a meeting is deleted, whether Markdown export is on or off. Unedited notes are removed from the current export folder.
- If a note you edited can't be read, for example because of permissions, a disk error or an iCloud file that is only in the cloud while you're offline, Chrupio can overwrite it at the next save or delete it when the meeting's title changes, without keeping a copy. Keep a copy of important edits elsewhere.
- After a restore, an edited note that can't be read or has no saved record of its contents can be overwritten. This is rare.
- If the new note can't be identified after a title change, the old note can stay and later be copied as "(edited …)". Notes exported before this release stay when their meeting is deleted, and an export still waiting when a meeting is deleted can bring its note back. Network and cloud notes folders haven't been tested.

### Install and update

- If the installer's output is cut off and its last check fails, it may not put the previous app back. Run it directly in Terminal with its output visible.
- The installer checks only the first running Chrupio it finds, and can show raw `mv` or `rm` errors. Follow its last message.
- Chrupio can still be opened after the installer's last check, before the install finishes. Don't open it until the installer is done.
- Updates discard changes to tracked files in `~/.chrupio/source` and delete new files there, but ignored files, Git repositories inside it and `skip-worktree` edits can stay and affect the build. For a clean copy, move the folder aside. Your own Git hooks, filters and `insteadOf` settings still apply during the download, and can run code or change the source. If `.build` in that folder was a link, the update replaces the link (not what it pointed to), so the next build can take longer.
- If the app's own build can't be read, the update check fails.

## Building from source

```sh
scripts/install.sh
```

`scripts/install.sh` builds the current checkout and installs it; it's what the one-line installer runs. It installs `cmake` with Homebrew if it's missing, downloads the whisper `small` and voice-activity models, builds whisper.cpp into the app bundle, builds the app and installs it in the same place as the installer: over a copy in `/Applications`, otherwise in `~/Applications` (see [Install](#install)). Parakeet is fetched by the app on the first Polish call; to fetch it ahead of time, run `/Applications/Chrupio.app/Contents/MacOS/Chrupio --download-parakeet` (or the same path under `~/Applications`). It needs macOS 15.6 or later and full Xcode 26 or newer; the command-line tools alone can't build it.

Run the tests with `swift test`, `node --test 'extension/tests/*.test.mjs'` and `/bin/bash scripts/tests/install.test.sh` (the installer tests, about a minute and a half). `scripts/build-app.sh` signs ad hoc, so macOS asks for the microphone and screen-recording permissions again after each rebuild; `CHRUPIO_DEV_IDENTITY=1 scripts/build-app.sh` adds a trusted self-signed identity to your login keychain so they stay granted. That is for developers only. A local build with a higher build number than the newest release ignores updates up to that number, so reinstall from current source afterwards.

## Contributing

Bug reports and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md). Report security problems privately, as [SECURITY.md](SECURITY.md) explains.

## Uninstall

1. In Chrupio, open **Settings > Claude Code** and click **Disconnect from Claude Code**. This removes Chrupio's meeting tools and hooks from every Claude Code folder Chrupio set up.
   If Chrupio is already deleted, run `claude mcp remove --scope user chrupio`, then remove the hooks that run `chrupio-mcp` from `~/.claude/settings.json`.
2. Delete the backups Chrupio made of your Claude Code files, once Claude Code works as you want: `~/.claude.json.chrupio-backup*` and `~/.claude/settings.json.chrupio-backup*`, and the same names in any other Claude folder (`~/.claude-*` or `$CLAUDE_CONFIG_DIR`). They can hold your MCP server secrets and Claude Code project history.
3. Quit Chrupio and move `Chrupio.app` from Applications to the Trash. Also check `/Applications` and `~/Applications` for the hidden copies `.Chrupio.app.old` and `.Chrupio.app.new` (Cmd+Shift+. shows them in Finder) and delete them.
4. Remove the Chrupio extension from `chrome://extensions`, then delete its folder: `rm -rf ~/Documents/Chrupio/Chrome\ Extension`. If you used an earlier version of Chrupio, also delete `~/Library/Application Support/Chrupio/ChromeExtension` and `~/Desktop/Chrupio Chrome Extension`.
5. To delete the app's settings: `defaults delete com.chrupio.app`
6. To delete the installer's source and build files: `rm -rf ~/.chrupio`. No meetings are kept there.
7. To delete your meetings as well, run the command below. **This permanently deletes every recording, transcript, summary and note Chrupio made, and it can't be undone.** It also deletes the speech models, voice prints, diagnostics and the Stop file (`stop-blocks.json`). Skip it to keep them.

   ```bash
   rm -rf ~/Library/Application\ Support/Chrupio ~/Chrupio\ Notes
   ```

   If you chose another notes folder in Settings, delete that folder instead of `~/Chrupio Notes`.

## License

GPL-3.0. See [LICENSE](LICENSE).
