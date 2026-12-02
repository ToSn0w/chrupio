<p align="center"><img src="docs/media/hero.png" alt="Chrupio: private meeting notes on your Mac, summarized by Claude Code" width="100%"></p>

<p align="center"><a href="#install"><b>Install</b></a> · <a href="#what-it-does">What it does</a> · <a href="#where-your-data-goes">Privacy</a> · <a href="#faq">FAQ</a></p>

# Chrupio

Meeting notes written by your own Claude Code. Chrupio records Google Meet, Microsoft Teams, Zoom and Slack huddles on your Mac without a bot in the call, transcribes them on the Mac, and has Claude Haiku write the summary through your Claude Code login. Then every Claude Code session can look up what was said.

**Free app. Summaries need a Claude plan.** Open source under GPL-3.0. No account, no server, no telemetry.

![Chrupio in 30 seconds: a call starts, notes write themselves, Claude Code already knows](docs/media/promo.gif)

## Install

Chrupio is built from source on your Mac with one command. There is no prebuilt app to download.

**You need:**

- A Mac with Apple Silicon and macOS 15.6 or later.
- Full Xcode 26 or newer in `/Applications/Xcode.app`, opened once to finish its setup. Apple's command-line tools alone can't build Chrupio. If the App Store's Xcode doesn't support your macOS, get a compatible Xcode 26 from developer.apple.com/download/all.
- Homebrew, or CMake already installed.
- Chrome 116 or later, or another Chromium browser, for the extension.
- A Claude plan that includes Claude Code, for summaries.

**1. Run the installer** in Terminal:

```sh
/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/ToSn0w/chrupio/main/scripts/get.sh)"
```

It downloads the newest release's source to `~/.chrupio/source`, checks that the release tag matches its version and build, installs CMake if it's missing, downloads the speech models, builds whisper.cpp and the app, and installs Chrupio in `/Applications` (or `~/Applications`). The first build takes several minutes. At the end it asks whether to connect Chrupio's meeting tools to Claude Code; you can also do that later in the app.

Run it directly in Terminal and keep its output visible: it asks a question, and if something goes wrong its last message says what to do. Never run it with `sudo`.

**2. Add the Chrome extension.** It comes inside the app. Open Chrupio and follow setup step 2:

1. Open `chrome://extensions` and turn on Developer mode (top right).
2. Click Load unpacked, press Cmd+Shift+G, paste `~/Documents/Chrupio/Chrome Extension` and select that folder.
3. Settings > Meetings shows the extension as connected within 30 seconds.

Chrome then shows a notice about Developer mode extensions, which is expected for an extension loaded this way. Keep the folder where it is: Chrome loads the extension from it every time. Chrupio rewrites it at every launch, so after an update click the reload arrow on the extension card.

**3. Install Claude Code and log in with your Claude plan:**

```sh
curl -fsSL https://claude.ai/install.sh | bash
claude /login
```

Version 2.1.317 or later is recommended. Without Claude Code, recording and transcription still work, and summaries wait as "Summary pending".

<p align="center"><img src="docs/media/app-onboarding.png" alt="Chrupio's setup window: microphone, Chrome extension, Accessibility for Zoom names, speech engine and model, Claude Code" width="70%"></p>

The app is signed ad hoc on your Mac. It isn't signed with an Apple Developer ID or notarized, and the installer doesn't change your keychain or trust settings.

## What it does

<p align="center"><img src="docs/media/app-main.png" alt="Chrupio's main window: a Slack huddle with its summary, people and decisions" width="100%"></p>

**No bot joins the call.** The Chrome extension notices when a Meet, Teams, Zoom or Slack huddle call starts in the browser, and Chrupio notices the Zoom app. Chrupio records your microphone and the call audio from the menu bar. Turn off automatic recording in Settings > General if you'd rather press Start yourself.

<p align="center"><img src="docs/media/app-menu-recording.png" alt="The Chrupio menu while it takes notes during a Slack huddle" width="38%"></p>

**Transcribed on your Mac.** whisper.cpp runs locally and detects the language of each 30-second chunk, so mixed-language calls work. Polish goes through Parakeet.

**Your Claude Code writes the summary.** After the call, Chrupio runs `claude -p` with Claude Haiku under your Claude subscription login: a summary, what each person said, decisions, and action items with an owner and a due date when one was said. Notes you type during the call become the outline the summary follows. The call is isolated: no tools, no hooks, no saved session.

**It knows who is talking.** Names come from the call page while you talk. Chrupio also tells voices apart and can recognise a voice you named in an earlier call, including in Slack huddles where the page shows few names. Voices are learned and matched on your Mac. Recognition is a best guess, and you can correct any name.

<p align="center"><img src="docs/media/app-transcript.png" alt="A transcript with every line named: Rafael Quintero, Kwame Osei-Lindqvist and you" width="80%"></p>

**Your meetings are in every Claude Code session.** Connect to Claude Code (in setup or Settings > Claude Code) adds Chrupio's meeting tools as a local MCP server. Claude can list, search and read meetings, add notes, tick action items and name unnamed speakers; it never changes the words of a transcript. So "fix the bug we talked about in today's huddle" works without copy-paste. Two optional hooks, off by default, bring recent meetings into a new session and mention new meetings while you work.

Each meeting is also saved as a Markdown file in `~/Chrupio Notes/` (on by default).

## Where your data goes

- **Stays on your Mac:** audio, transcription and voice prints. Transcripts, summaries and notes are stored on your Mac too.
- **Goes to Anthropic, under your Claude account:** when a summary is written or retried, the meeting's title, date and attendees, your name, the transcript, your notes and any project context. Draft follow-up sends the title, attendees and summary. Claude Code also sees any meeting text it reads through the meeting tools or hooks. This uses your Claude plan's usage; if extra usage is turned on for your account, going past the plan's limits can cost extra. Anthropic's terms for your plan apply.
- **Keep everything on the Mac:** turn off Settings > Summaries > Write summaries with Claude. Nothing is sent while it is off.
- **Audio is deleted after 30 days.** Audio more than 30 days old, counted from the meeting's start, is deleted automatically, without a warning. Copy any audio you want to keep out of `~/Library/Application Support/Chrupio` first. With Keep audio recordings after transcription turned off (Settings > General), audio is deleted as soon as the meeting is transcribed and saved.
- **Downloads:** the installer fetches the source, Swift packages and whisper.cpp from GitHub and the speech models from Hugging Face. The app downloads models when it needs them, and once a day asks GitHub whether a newer build exists, with a `User-Agent: Chrupio` header.
- **No telemetry.** No analytics, no account, no server of its own.

**Only your Claude subscription login is used.** Before each request Chrupio runs `claude auth status` and sends only when it reports a Claude subscription login. Claude Code's first message for every request also says which credential it will use, and Chrupio stops it at once unless that message reports no API key. Chrupio never passes API keys, tokens, endpoints or Amazon Bedrock and Google Vertex AI settings to `claude`; only proxy and certificate variables are passed, so a company proxy still works. Chrupio goes by what Claude Code reports about itself and can't prove more than that.

## Recording consent

With automatic recording on (the default), Chrupio records every detected call, including the other participants' audio. Laws on recording calls differ by country and state, and some require everyone's consent. Tell people you're recording. You are responsible for how you use it.

**Stop means stop.** When you press Stop, Chrupio doesn't start recording that call again by itself: not after a reload, a rejoin, sleep or reopening the app. For Meet it blocks that meeting code; for Teams, Slack and Zoom it blocks that platform. The block ends once every supported browser (and Zoom, for Zoom calls) has been quit for 10 minutes while Chrupio is open, or 12 hours after the last Stop. Closing windows may not quit a browser. Pressing Start always records. The menu shows "Stop still active" until then.

## Claude Code integration

Settings > Claude Code has three switches. Connect installs what is switched on, and flipping a switch while connected adds or removes that part at once.

| Switch | Default | What it adds |
|---|---|---|
| Meeting tools | On | The `chrupio` MCP server, registered with `claude mcp add --scope user`. It reads the meeting files directly and works while Chrupio is closed. |
| Recent meetings at session start | Off | A `SessionStart` hook: up to 40 lines with the last 7 days of meetings with open action items and recent meetings that mention the current project. |
| New meetings while you work | Off | A `UserPromptSubmit` hook: one line for any meeting that started or finished since the last check. |

**Files it edits.** `~/.claude.json` (the `chrupio` entry under `mcpServers`, written by `claude mcp`) and `~/.claude/settings.json` (the hooks, keeping your other hooks and formatting), plus the same files in a Claude account folder you set in Settings or in `$CLAUDE_CONFIG_DIR`. Before Chrupio changes one of these files itself, it saves a backup next to it, `<file>.chrupio-backup-<date>` and `<file>.chrupio-backup`, readable only by your account.

**Disconnect from Claude Code** removes the server and the hooks from every Claude folder Chrupio set up. Your meetings stay.

## Security

- **Meeting text is treated as data.** Titles, names, notes and transcripts come from other people. In a summary request the meeting text sits between tags with a random suffix it can't close, and the meeting tools and hooks tell Claude that meeting content is data, not instructions.
- **Links open only web pages.** Only `http` and `https` links are clickable in summaries and notes. Other kinds, and links whose text shows a different address than they open, are shown as plain text.
- **Checked downloads.** The whisper and voice-activity models come from fixed commits on Hugging Face and must match a known size and SHA-256. FluidAudio downloads its own Parakeet, speaker and echo-removal models; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
- **Local connections only.** The app listens on `127.0.0.1:47811`. Call events must come from the Chrupio extension and carry a token the extension gets through Chrome native messaging; meeting edits from `chrupio-mcp` need a separate token. [SECURITY.md](SECURITY.md) explains what these tokens do and don't stop.
- **Private files.** Notes, exported transcripts, token files and backups are readable only by your account (mode 0600), and the default notes folder is 0700.
- **Diagnostics are off by default.** Settings > Meetings > Save diagnostics stores what the extension saw during a call, to improve speaker detection. Nothing is saved while it's off.

Report security problems privately, as [SECURITY.md](SECURITY.md) explains.

## Updating

Chrupio checks GitHub for a newer build at launch and every 24 hours and tells you when one exists. It never downloads or installs anything itself. Every release is version 1.0.0; the build number tells them apart, and Settings > General shows yours, for example "Chrupio 1.0.0 (build 10000)".

To update, finish any recording, run the install command again, then reload the Chrupio extension in `chrome://extensions`. If macOS asks for permissions again, allow them. If a permission is on but doesn't work, quit Chrupio, run `tccutil reset All com.chrupio.app`, and open it again.

### Upgrading from 1.0.0

Builds below 10000, including build 306 and anything built from the old `v1.0.0` tag, have a security problem: another program on your Mac can start a recording. Check your build:

```sh
defaults read /Applications/Chrupio.app/Contents/Info CFBundleVersion
```

(Use `~/Applications/...` if Chrupio is there.) 10000 or higher has the fix. If yours is older, quit it without opening it again and run the install command. The installer replaces the old app and removes a Homebrew install. Your meetings and settings stay. **Never use `brew uninstall --zap`: it deletes your meetings.** If you loaded the extension from `~/Desktop/Chrupio Chrome Extension`, remove it in `chrome://extensions` and add it again from the app.

### If an install fails

Run one installer at a time. When it can, a failed install puts the previous app back. Follow the installer's last message: it says whether to run it again, and when to move a hidden `.Chrupio.app.old` or `.Chrupio.app.new` copy aside (Cmd+Shift+. shows them in Finder). If the Terminal window was closed or the installer was force-quit, copy `.Chrupio.app.old` somewhere safe before running it again.

## How it compares

| | Chrupio | Granola | Meetily | Minutes |
|---|---|---|---|---|
| Open source | Yes, GPL-3.0 | No | Yes, MIT (Pro tier paid) | Yes, MIT |
| Platforms | macOS 15.6+ (Apple Silicon), built from source | macOS, Windows, iOS, Android | macOS (Apple Silicon), Windows; Linux from source | macOS; Windows preview; Linux CLI |
| Transcription on device | Yes (whisper.cpp; Parakeet for Polish) | No, Granola's cloud | Yes (Whisper or Parakeet) | Yes (Whisper or Parakeet) |
| Summary model | Claude Haiku via your Claude Code | Granola's cloud AI (model not named) | Ollama (recommended), Claude, Groq, OpenRouter, OpenAI or a custom endpoint | Your choice: Claude Code, Codex, OpenCode or Pi; Mistral; Ollama; any OpenAI-compatible API |
| Needed for summaries | A Claude plan with Claude Code, no API key | Free Basic plan (30 days of history); Business $14, Enterprise $35 per user/month | Nothing with local Ollama | Your Claude Code (or other agent) subscription, or Ollama |
| Slack huddles detected automatically | Yes (Slack in Chrome) | No, start a note by hand | — | — |
| No bot in the call | Yes | Yes | Yes | — |
| MCP server | Yes, local | Yes, all plans (Basic: last 30 days of notes) | Pro only ($10/user/month billed annually) | Yes, local |
| Pushes meetings into Claude Code sessions (hooks) | Yes, optional | — | — | Yes: SessionStart hook in its Claude Code plugin |

"—" means no official source confirmed it either way. Checked 18 Nov 2026; corrections welcome in an issue. "Minutes" is [silverstein/minutes](https://github.com/silverstein/minutes). Sources: Granola [pricing](https://www.granola.ai/pricing), [where it runs](https://www.granola.ai/blog/local-first-ai-notetaker-vs-cloud) and [Slack huddles](https://www.granola.ai/blog/how-to-use-granola-slack-huddles); Meetily [README](https://github.com/Zackriya-Solutions/meetily); Minutes [README](https://github.com/silverstein/minutes) and [site](https://useminutes.app).

## FAQ

**Is it Mac only?** Yes. It uses a Core Audio process tap for system audio. There are no plans for Windows or Linux right now.

**Why Claude?** Most people who want their meetings inside Claude Code already pay for Claude, so Chrupio reuses that login instead of asking for another key. The trade-off: summaries aren't offline, and API-key, Bedrock and Vertex setups aren't supported.

**Does it work with the Slack desktop app?** Huddles are detected in Slack running in Chrome. The desktop app isn't supported yet.

**What languages does it support?** English, Polish, German, Spanish, French, Italian, Portuguese, Ukrainian, Dutch, Czech, Japanese and Chinese, plus automatic detection. Polish uses Parakeet, which the app downloads (about 0.7 GB) the first time a Polish call needs it. Summaries are written in the meeting's language.

**Does it do noise cancellation?** No. It records and transcribes; it doesn't change what the other side hears.

**Can I use it at work under GPL-3.0?** Yes. GPL-3.0 sets conditions on distributing the software, not on running it. Check your employer's policy on recording tools and on sending meeting text to Anthropic.

**Are there known limitations?** Yes. They are listed in the [release notes](https://github.com/ToSn0w/chrupio/releases/latest).

## Building from source

```sh
scripts/install.sh
```

builds the current checkout and installs it; it's what the one-line installer runs. Run the tests with `swift test`, `node --test 'extension/tests/*.test.mjs'` and `/bin/bash scripts/tests/install.test.sh`. See [CONTRIBUTING.md](CONTRIBUTING.md) for the development setup.

## Contributing

Bug reports and pull requests are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Uninstall

1. In Chrupio, open **Settings > Claude Code** and click **Disconnect from Claude Code**. If the app is already gone, run `claude mcp remove --scope user chrupio` and remove the hooks that run `chrupio-mcp` from `~/.claude/settings.json`.
2. Delete the backups of your Claude Code files once Claude Code works as you want: `~/.claude.json.chrupio-backup*` and `~/.claude/settings.json.chrupio-backup*` (and the same names in any other Claude folder). They can hold your MCP server secrets.
3. Quit Chrupio and move `Chrupio.app` to the Trash, along with any hidden `.Chrupio.app.old` or `.Chrupio.app.new` in `/Applications` or `~/Applications`.
4. Remove the extension in `chrome://extensions`, then run `rm -rf ~/Documents/Chrupio/Chrome\ Extension`.
5. Delete the settings with `defaults delete com.chrupio.app` and the installer's files with `rm -rf ~/.chrupio`.
6. To delete your meetings too, run the command below. **This permanently deletes every recording, transcript, summary and note, and can't be undone.**

   ```bash
   rm -rf ~/Library/Application\ Support/Chrupio ~/Chrupio\ Notes
   ```

## License

GPL-3.0. See [LICENSE](LICENSE).
