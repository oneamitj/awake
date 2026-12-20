<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Awake icon">
</p>

<h1 align="center">Awake</h1>

<p align="center">A small macOS menu bar app that keeps your Mac from sleeping.</p>

<p align="center"><a href="https://amitj.me/awake/">Website</a> · <a href="https://github.com/oneamitj/awake/releases/latest">Download</a></p>

- Cup icon in the menu bar. While active it becomes a coffee-colored pill with a live countdown (`14:32`, or `∞`).
- Keep awake for 15, 30 or 60 minutes, any number of minutes, or until stopped. **+15m** extends a running timer.
- **Keep awake while agents work**: stays awake while a coding agent is busy, so long agent sessions aren't cut off by sleep. The pill reads `agent` while it holds.
- Optional "keep display on too" (otherwise only system sleep is blocked).
- Launch at login, and a one-click check for updates.

Requires macOS 14 or later. Universal binary (Apple silicon and Intel).

## Coding agents

With **Keep awake while agents work** on, Awake looks for these agents every 10 seconds: Claude Code (CLI, desktop app and IDE extensions), Codex, Gemini CLI, Kiro CLI, Amazon Q, Cursor Agent, opencode, Amp, Aider, Copilot CLI, Goose, Crush, Droid and Qwen Code.

- An agent counts as working while it streams a reply, saves its transcript or edits files, or while the builds, tests and shells it started use CPU. An agent left open at its prompt doesn't keep the Mac up.
- After the last work, Awake waits 90 seconds before allowing sleep, which bridges short pauses between replies.
- Detection runs as you, with no admin rights, and reads only process names, arguments, CPU time and how many bytes the agent wrote.
- Closing the lid still sleeps the Mac; macOS doesn't let apps block that.

To see what Awake detects, run `/Applications/Awake.app/Contents/MacOS/Awake --scan-agents`.

## Install

Download from [Releases](https://github.com/oneamitj/awake/releases/latest):

- **Awake-x.y.dmg**: open it and drag Awake to Applications.
- **Awake-x.y.zip**: unzip and move Awake.app to Applications.

The app is not notarized, so macOS blocks the first launch. Either open it once and click **Open Anyway** in System Settings → Privacy & Security, or run:

```bash
xattr -dr com.apple.quarantine /Applications/Awake.app
```

## Build

Needs the Xcode command line tools (`xcode-select --install`).

```bash
./build.sh                # VERSION=1.1.1 ./build.sh to set the version
open build/Awake.app
```

Outputs `build/Awake.app`, `build/Awake-<version>.zip` and `build/Awake-<version>.dmg`.

- If Xcode 26 is installed, the build also compiles `Icon/AppIcon.icon` so macOS 26's dark and tinted icon styles keep the coffee look. Without Xcode the app still has its classic icon.
- The DMG window is styled by Finder, so the first build asks to let Terminal control Finder. `NO_DMG_STYLE=1 ./build.sh` skips it.

## License

[MIT](LICENSE)
