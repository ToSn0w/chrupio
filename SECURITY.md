# Security

## Reporting a vulnerability

Please report security problems privately through GitHub: on this repository, open the **Security** tab and click **Report a vulnerability**. Don't open a public issue for them.

Include what you found, the steps to reproduce it, and the Chrupio version and build number. Settings > General shows both at the bottom, for example "Chrupio 1.0.0 (build 10000)". This command always works: `defaults read /Applications/Chrupio.app/Contents/Info CFBundleVersion` (or the same path under `~/Applications`). You'll get a reply in that report.

## Supported versions

Only the newest release is supported. Any build below 10000, including build 306 and anything built from the old `v1.0.0` tag, isn't supported and has a known security problem: another program on the Mac can start a recording. See [Upgrading from 1.0.0](README.md#upgrading-from-100).

## How Chrupio is built and updated

There is no prebuilt app. `scripts/get.sh` looks up the newest release on GitHub, downloads that release tag's source over HTTPS, and checks that the tag matches its `VERSION.txt` and `BUILD.txt` before it runs anything from it. Then that release's `scripts/install.sh` builds and installs it on your Mac. Tags must look like `v1.0.0-b10000`, and builds start at 10000, so the old `v1.0.0` tag can't be installed this way.

The app is signed ad hoc on your Mac, so its signature doesn't prove who wrote the code. You are trusting this GitHub repository, the Swift package versions pinned in `Package.resolved`, the pinned whisper.cpp commit, and your own build tools. Your own Git hooks, filters and `insteadOf` settings also apply while the installer downloads the source, and can run code or change it.

The app checks GitHub for a newer release at launch and every 24 hours (sooner again after a failed check). It sends `User-Agent: Chrupio`, so GitHub sees that and your IP address. It reads only a tag in the `v<version>-b<build>` form, compares build numbers only, and never downloads or installs anything: it shows the install command for you to run. If the app's own build can't be read, the check fails.

## What Chrupio does to stay safe

The [Security section of the README](README.md#security) lists how Chrupio handles meeting text, links, downloads, the local connection to the Chrome extension and Claude Code, and file permissions.

## The local port and its tokens

The app listens on `127.0.0.1:47811`. Anything on the Mac can connect to that port, so each kind of request has to prove where it comes from.

**Extension events** (`POST /v1/event`, `/v1/hello`, `/v1/snapshot`) can start a recording. They need two things:

- The `Origin` header of the Chrupio extension. Browsers set this header themselves, so a web page or another extension can't pretend. A program outside a browser can send any header it likes, so this alone is not enough.
- A token, sent as `Authorization: Bearer ...`. The app creates it at first launch in `~/Library/Application Support/Chrupio/extension-token` (mode 0600). The extension gets it through Chrome native messaging: the browser starts the bundled `chrupio-mcp` only for the extension ID named in `com.chrupio.host.json`, and `chrupio-mcp` checks that ID again before it answers. The extension keeps the token in `chrome.storage.session`, which content scripts and web pages can't read.

A request with the right Origin and no valid token gets a 401 and starts nothing. `GET /health` needs no token and returns only the app's name and version; the extension's popup shows "Connected" only after an authorized request was accepted, not from `/health`.

**Meeting edits** (`POST /v1/meetings/edit`) need a second, different token from `local-api-token` in the same folder, and are refused when they carry an Origin header at all. The extension's token doesn't work there.

What the extension token stops:

- A program running as another account on the same Mac. It can reach the port but can't read the token file.
- A sandboxed app that may open network connections but can't read your files.
- Anything that can only make HTTP requests to localhost and guess headers.

What it doesn't stop:

- A program running as your account without a sandbox. It can read `extension-token` (and `local-api-token`), or run `chrupio-mcp` the way the browser does. Such a program can already read your meetings folder, so the tokens are not a defence against it.
- A program that takes port 47811 while Chrupio isn't running. The extension would send it the token on its next request. Chrupio never shares the port, so this needs Chrupio to be closed first; the token then works against the app once it runs again. Deleting `extension-token` and reopening Chrupio makes a new one.

The native messaging manifest is the only file Chrupio writes into a browser's folder. If the old `~/Desktop/Chrupio Chrome Extension` folder exists, Chrupio also reads Chrome's `Local State`, `Preferences` and `Secure Preferences` files to see whether an extension is still loaded from it.

## The Chrome extension folder

The extension is installed from the app (setup step 2 or Settings > Meetings). There is no separate download: Chrupio carries the extension inside the app and writes it to `~/Documents/Chrupio/Chrome Extension` at every launch. Chrome loads the extension from that folder each time it starts, so the folder must stay there. A program running as your account can change the files in it; Chrupio writes them again at the next launch, which also repairs a folder deleted by accident. A folder from an earlier version at `~/Library/Application Support/Chrupio/ChromeExtension` is still updated. The much older `~/Desktop/Chrupio Chrome Extension` is never updated, so remove an extension loaded from there.

## Summaries and credentials

Before each summary request, Chrupio runs `claude auth status` and sends the request only when it reports a Claude subscription login. If the answer is unclear, nothing more is sent. Then, for every request, Chrupio reads the first message Claude Code prints, which comes before it sends the request and says which credential it will use. Unless it reports no API key or key helper (`apiKeySource` is `"none"`), Chrupio stops Claude Code at once, reads nothing from it, and shows "Chrupio couldn't confirm your Claude subscription login, so it didn't send anything more. Update Claude Code and check that you're signed in with your Claude plan." Chrupio doesn't pass API keys, tokens, endpoints or Amazon Bedrock and Google Vertex AI settings from its environment to `claude`; only `HTTPS_PROXY`, `HTTP_PROXY` and `NO_PROXY` (upper and lower case) and `NODE_EXTRA_CA_CERTS` are passed. Both checks rely on what Claude Code reports about itself: Chrupio can't prove which login Claude Code really uses beyond that. A Claude Code version number doesn't prove which login is used. Summaries use your Claude plan's usage, which can cost extra if extra usage is turned on.
