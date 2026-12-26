# CodexReset

<img width="1280" height="258" alt="image" src="https://github.com/user-attachments/assets/766c58f1-5264-469b-b641-bfe8787caefa" />

**An app that keeps Codex on the job.**

A tiny macOS menu-bar companion for the **Codex** desktop app. It watches your
5-hour / 1-week usage windows, detects conversations that were paused because
you hit your usage limit, and **automatically resumes them with “继续” (or any
command) the moment your usage is back** — so you never have to babysit the
"upgrade / try again at HH:MM" wall again.

> Not an official OpenAI product. CodexReset is an independent, open-source
> utility that only talks to the local Codex app on your own machine.

---


<img width="2048" height="1218" alt="image" src="https://github.com/user-attachments/assets/c4ddef65-c347-40ff-8487-13db60605e76" />




## Why

When a Codex session hits its usage cap, Codex pauses the active conversation
and says something like:

> You've reached your usage limit. Upgrade your plan or top up to continue, or
> try again at 13:18.

Usage resets on a rolling **5-hour window**, and every paused conversation has
to be manually continued by switching to it and typing "继续". If you run
several agents/projects at once, that's a lot of babysitting.

**CodexReset does it for you.**

## Features

- **Menu-bar status** — live 5h / 1w usage bars, next-reset countdown, plan
  type and credit balance at a glance.
- **Auto-resume** — when enabled, resume checked chats after confirming quota
  availability, ownership and the latest usage-limit failure.
- **Usage-limited chats** — Overview shows unresolved interruptions first.
  Settings → Automatically select usage-limited chats defaults to on. Existing
  saved selections remain manual. Deselecting a row or a section opts out for
  that failed turn across refreshes and restarts. A new interruption may be
  selected again. Turning the preference off removes only automatic checks.
  Continue Now also accepts manually checked idle chats. Automatic checks
  apply only to the specific failed turn shown.
- **Browse all conversations** — every project and its conversations are listed
  (grouped by project, archived and sub-agent threads filtered out). Check any
  conversation, even one that isn't paused yet, to include future usage-limit interruptions. Completed and active conversations are never automatically continued.
- **Double-click to jump** — opens the conversation in Codex via its deep link.
- **Usage history timeline** — each 5h window reset is recorded automatically,
  so you can see the exact time usage recovers every day.
- **Detects pauses for you** — conversations stopped by
  `usageLimitExceeded` are found automatically, with their recovery time shown.
- **CLI mode** — `--query` prints usage, `--continue <thread_id>` resumes one
  thread from the terminal.

### How auto-resume works

Automatic recovery requires a selected conversation whose **latest** turn failed with
`usageLimitExceeded`. Selection and interruption-scoped recovery outcomes survive relaunch.
Every dispatch rechecks account ownership, local metadata, the current protocol turn,
all reported quota constraints, and the global switch. A reset timestamp alone never
permits submission. Startup, wake and reconnect use the same reconciliation path.

The local app-server is the submission channel. Current CLIs expose an existing desktop
control socket through `app-server proxy`; a private instance is used when desktop control
is unavailable. Stored permissions and working directories are not overridden. The Log
reports waiting, preflight, confirmed acceptance, retry, failure and uncertain outcomes.
Acceptance means a new turn was acknowledged, not that its task completed successfully.

A request with an unknown outcome is **not automatically retried**, including after a
restart. Inspect the original conversation before continuing manually in the desktop app.
There is no documented atomic compare-and-start operation or idempotency key in the
inspected protocol, so concurrent external activity cannot provide an exactly-once guarantee.

Safe targeting requires account ownership (`creator_account_id` in state metadata and
`workspaceRouting.chatgptAccountId` in `account/read`), signed-in user ownership
(`creator_user_id` / `userId`), the latest rollout turn, and the
protocol's `canAcceptDirectInput` capability. Missing metadata or incompatible schemas defer
recovery rather than guessing, including a user change within the same workspace. Existing
interruption journal keys are retained so upgrading does not replay accepted work. A private server may reject a thread owned by the desktop. Private turns that request
permission can remain pending; this app reports the request and never grants approval.
Live approval routing back to the desktop has not been verified.
GUI typing is disabled because the existing coordinate-based fallback cannot verify the
conversation, active turn or user draft. Accessibility permission alone does not make it safe.

`Continue Now` also checks quota and thread identity, and may explicitly continue other idle
selected conversations. `--query` never dispatches. `--continue <thread_id>` targets only that
conversation without changing selection; when using a private server it stays running until
the accepted turn ends so that exiting does not kill the resumed task.

Compatibility investigation used desktop 26.1209.22210 (`ChatGPT.app`, bundle
`com.openai.codex`) and bundled CLI 0.177.1. That CLI marks the old `remote_control` feature
as removed, and the legacy control socket was absent locally. Enabling the legacy setting
or restarting the desktop app is not assumed to restore it. Live message delivery was not
used for testing; synthetic SQLite, quota and protocol fixtures validate the recovery path.

## Requirements

- macOS 14+
- The [Codex desktop app](https://openai.com/codex/) (this is a companion, it
  doesn't bundle Codex itself)
- Xcode command line tools for building (`xcode-select --install`)

## Install & run

### Build

```bash
git clone https://github.com/boyso/codex-reset.git
cd codex-reset
swift build -c release
```

### Use as a menu-bar app (recommended)

```bash
./make_app.sh              # builds & installs /Applications/CodexReset.app
./install_launchagent.sh   # (optional) auto-start at login via LaunchAgent
```

Then click the menu-bar icon to open the panel. Optionally:

- The panel retains the existing Accessibility status and settings shortcut.
  Permission alone does not enable GUI submission; exact targeting must also be verified.
- The legacy **remote_control** setting applies only to compatible older desktop versions.
  Current CLIs may mark that feature removed; see compatibility notes above.
  Recovery never enables desktop control or restarts Codex automatically.

### CLI only

```bash
.build/release/CodexReset --query                    # usage + paused threads
.build/release/CodexReset --continue <thread_id>     # resume one thread now
```

## Configuration

| Setting | Where |
|---|---|
| Auto-resume on/off | panel toggle `用量恢复后自动继续` |
| Command sent | panel `指令` field (default `继续`) |
| Which conversations | checkbox list in the panel |
| `remote_control` | panel toggle (writes `config.toml`) |
| `CODEX_HOME` | env var overrides `~/.codex` (advanced) |

## Privacy

- CodexReset reads only **local** files (`~/.codex` state and history
  databases, read-only) and talks to Codex's local app-server over a local
  socket.
- No data leaves your machine. No account, no telemetry.

## Building the .app icon

`Resources/generate_icon.py` turns a transparent-background/irregular
`logo.png` into a proper `AppIcon.icns` (center-padded to a square canvas,
LANCZOS scaling). Replace `logo.png` and re-run `./make_app.sh`.

## Contributing / disclaimer

PRs and issues are welcome. This project was reverse-engineered from local
behavior and may break when Codex updates — please open an issue with the
error and version. Use at your own risk; automated "继续" will consume usage in
the normal way within your plan.

## License

[MIT](LICENSE) © 2026 BOYSO
### Recovery regression tests

```bash
swift test
swift build -c release
mkdir -p /tmp/recovery-preview
INSTALL_DIR=/tmp/recovery-preview ./make_app.sh
```

Create the packaging destination first: the existing script falls back to
`~/Applications` when the requested directory does not exist or is not writable.
The regression suite uses temporary synthetic databases and isolated preferences; it
does not resume installed conversations or require a real quota reset.
