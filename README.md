# CodexReset

<img width="1280" height="258" alt="CodexReset red reset button logo" src="https://github.com/user-attachments/assets/766c58f1-5264-469b-b641-bfe8787caefa" />

**An app that keeps Codex on the job.**

CodexReset is a small macOS menu-bar companion for the **Codex** desktop app.
When a usage limit interrupts your work, it can send **Continue** or a custom
command to selected chats once usage is available again.

> Not an official OpenAI product. CodexReset is an independent, open-source
> utility that only talks to the local Codex app on your own machine.

---

| Overview | Settings |
| --- | --- |
| <img src="Resources/Screenshots/command.png" width="380" alt="Overview showing two paused chats, one checked manually, and Command set to Continue" /> | <img src="Resources/Screenshots/settings.png" width="380" alt="Settings with Show all chats enabled, English selected and remote_control off" /> |

Select chats in **Overview** and expand **Command** to edit the message.
Turn off **Auto-continue after usage resets** to stop automatic sends.

<details>
<summary>Usage History and Log after a simulated reset</summary>

| Usage History | Log |
| --- | --- |
| <img src="Resources/Screenshots/history.png" width="380" alt="Usage History showing four five-hour windows and the next reset" /> | <img src="Resources/Screenshots/log.png" width="380" alt="Log showing usage recovery at four percent in a simulated reset" /> |

</details>

*Screenshots use sample chats and simulated usage. No live messages were sent.*

## Why

When a Codex session hits its usage cap, Codex pauses the active conversation
and says something like:

> You've reached your usage limit. Upgrade your plan or top up to continue, or
> try again at 13:18.

You can return to each paused chat and type `Continue` yourself. If several
projects hit the same limit, you may have to repeat that step in every project.

**CodexReset does it for you.**

## Features

- **Menu-bar status** — see usage and the reset countdown when available.
  Open the panel for your plan and credit balance when Codex reports them.
- **Usage windows** — the panel labels the primary and secondary bars **5h usage**
  and **1 week**. These labels assume the standard five-hour and weekly windows.
- **Auto-resume** — when the app detects a change from limited to available
  usage, it can send `Continue` to checked chats. Initially, no chats are
  selected in **Paused chats**. Check individual chats or use **Select all**.
- **All chats** — expand the list to select other conversations, including
  ones that aren't paused. Chats are grouped by project, excluding archived
  and subagent threads.
- **Double-click to jump** — opens the conversation in Codex via its deep link.
- **Usage History** — review observed five-hour windows, their start times,
  the next reset and usage at the time of recording.
- **Log** — check the activity log for connection and recovery events.
- **Pause detection** — the app looks for `usageLimitExceeded` failures and
  shows the recovery hint when available.
- **CLI mode** — `--query` prints usage, `--continue <thread_id>` resumes one
  thread from the terminal.

### How auto-resume works

The menu-bar app tries the following channels in order.

1. **Local app-server (preferred)** — talks to Codex's bundled local
   app-server (`remote_control` or a spawned private instance) and starts a new
   turn with your command. No accessibility permissions needed.
2. **GUI fallback** — if the app-server attempt fails, CodexReset
   deep-links into Codex, focuses the input box, pastes your command and sends
   it with **⌘Enter** (requires **Accessibility** permission).
   Check the active window and any unsent draft before using this fallback.

## Requirements

- macOS 14+
- The [Codex desktop app](https://openai.com/codex/) (this is a companion, it
  doesn't bundle Codex itself)
- Swift 5.9 or later and the macOS 14 SDK or later. Install Xcode or the
  Command Line Tools for Xcode (`xcode-select --install`).

## Install & run

### Build

```bash
git clone https://github.com/boyso/codex-reset.git
cd codex-reset
swift build -c release
```

### Use as a menu-bar app (recommended)

```bash
./make_app.sh
```

Open **CodexReset** from `/Applications` (or `~/Applications` if the system
folder isn't writable). Click the menu-bar item to open **Overview**, then
click the gear to open **Settings**. Choose **Language** → **English** to
follow these examples.

To start CodexReset now and at login, run the following instead of opening
it manually. This optional step installs a LaunchAgent for your user account.

```bash
./install_launchagent.sh
```

For GUI fallback, grant **CodexReset** access in **System Settings** →
**Privacy & Security** → **Accessibility**. Check the status at the bottom
of the panel. The local app-server channel works independently of Accessibility
authorization, even if the app is signed again.

### CLI only

Run these commands from the project directory after the release build.
The query prints usage and paused chats, including thread IDs and project
paths. Review the output before sharing it.

```bash
.build/release/CodexReset --query
```

To send your command to one chat, set `THREAD_ID` to its ID first. This
starts a real turn if accepted. The CLI does not use the GUI fallback.

```bash
.build/release/CodexReset --continue "${THREAD_ID:?Set THREAD_ID to the target chat ID}"
```

## Configuration

| Control | Where to find it |
|---|---|
| Language | Settings → **Language** defaults to **System**. Choose **English** or Simplified Chinese to override it. |
| Chat list | Enable **Show all chats** in Settings to see **All chats** in Overview. Expand it to select conversations. |
| Automatic sending | Overview → **Auto-continue after usage resets** is on by default. Turn it off to keep your selections without sending automatically. |
| Command | In Overview, expand **Command** to edit the message. The built-in default follows the language (`Continue` in English). Custom text is preserved. |
| Manual sending | **Continue Now** attempts to resume selected chats immediately. |
| `remote_control` | The switch in Settings writes to `config.toml`. Restart Codex for changes to take effect on versions that support this feature. Newer versions may ignore it. |
| `CODEX_HOME` | Set this environment variable before launch to override the default Codex directory (`~/.codex`). |

## Privacy

CodexReset reads local Codex state and history databases in read-only mode
and communicates with the local Codex app-server. It has no separate account
or telemetry. Commands sent through Codex use your normal Codex connection.

## Building the .app icon

Replace `logo.png` and run `./make_app.sh` again. With Pillow installed,
`Resources/generate_icon.py` centers the logo on a transparent square canvas
and uses Lanczos scaling to create `Resources/AppIcon.icns`. The fallback uses
`sips` and works best with a square logo.

## Contributing / disclaimer

PRs and issues are welcome. This project was reverse-engineered from local
behavior and may break when Codex updates — please open an issue with the
error and version. Use at your own risk. Sending `Continue` automatically counts
toward your normal plan usage.

## License

[MIT](LICENSE) © 2026 BOYSO
