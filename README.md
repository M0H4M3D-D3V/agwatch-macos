<img src="https://raw.githubusercontent.com/M0H4M3D-D3V/agwatch-macos/main/images/cover.png" alt="agwatch for macOS: AI coding limits in your menu bar" width="1200" />

[![CI](https://github.com/M0H4M3D-D3V/agwatch-macos/actions/workflows/ci.yml/badge.svg)](https://github.com/M0H4M3D-D3V/agwatch-macos/actions/workflows/ci.yml)
![macOS 11+](https://img.shields.io/badge/macOS-11%2B-0a50ff)
![Scripts only](https://img.shields.io/badge/scripts-only-0a50ff)
[![MIT](https://img.shields.io/badge/license-MIT-0a50ff)](LICENSE)

`agwatch-macos` puts your AI coding limits in the macOS menu bar. One look tells you how close you are to a limit. One click shows every limit, when it resets, and what your agents used.

It is the menu bar companion of [agwatch-cli](https://github.com/M0H4M3D-D3V/agwatch-cli).

- **No sign-in.** It uses the logins your coding agents already saved on this Mac.
- **Nothing to compile.** Plain scripts that run on tools macOS already has.
- **Private.** It talks only to your own providers. No account, no telemetry.

## Quick start

Try it without installing anything. It runs until you press Ctrl+C, then deletes itself:

```bash
curl -fsSL https://raw.githubusercontent.com/M0H4M3D-D3V/agwatch-macos/main/install.sh | bash -s -- try
```

Install it, now and at every login:

```bash
curl -fsSL https://raw.githubusercontent.com/M0H4M3D-D3V/agwatch-macos/main/install.sh | bash
```

Prefer to read the code first? Clone it and run the same commands from the folder:

```bash
git clone https://github.com/M0H4M3D-D3V/agwatch-macos.git
cd agwatch-macos
./agwatch-macos try
./agwatch-macos install
```

If macOS asks whether `security` may read **Claude Code-credentials**, choose **Always Allow**. That is the login Claude Code saved in your Keychain.

## What it shows

<img src="https://raw.githubusercontent.com/M0H4M3D-D3V/agwatch-macos/main/images/panel.png" alt="The panel: provider limits, local usage and settings" width="1200" />

| Part | What you see |
|---|---|
| **Provider limits** | Every limit of each provider: percentage used, what is left, and when it resets. Green, amber from 75%, red from 90%. |
| **Local usage** | Estimated cost, tokens, sessions and calls for today, 7 days or 30 days, by agent, model or project |
| **Refresh** | The last refresh time beside the refresh button, and a countdown to the next one |

The images use made-up data.

### In the menu bar

<img src="https://raw.githubusercontent.com/M0H4M3D-D3V/agwatch-macos/main/images/menubar.png" alt="Menu bar with percentages, or with the icon only" width="1200" />

Each provider shows its most-used limit: `AN` Anthropic, `OA` OpenAI, `Z` Z.AI, `OC` OpenCode Go. A `!` means 90% or more. In the settings you can keep only the icon and hover over it to see the percentages.

## It has no login of its own

This is the main difference from most limit trackers. `agwatch-macos` never asks you to sign in. It reads the logins your agents already have:

```mermaid
flowchart LR
  subgraph home["Your agents' home"]
    C["Claude Code login"]
    X["Codex login"]
    O["OpenCode login"]
    L["Session logs"]
  end
  A["agwatch-macos"]
  C --> A
  X --> A
  O --> A
  L --> A
  A -- "asks for your limits" --> P["Anthropic, OpenAI,<br/>Z.AI, OpenCode Go"]
  A --> M["Menu bar and panel"]
```

| Provider | Login it uses |
|---|---|
| **Anthropic** | Claude Code: the macOS Keychain, or `.claude/.credentials.json` |
| **OpenAI** | Codex: `.codex/auth.json`, or the OpenAI login in OpenCode |
| **Z.AI** | OpenCode: the Z.AI Coding Plan key in `.local/share/opencode/auth.json` |
| **OpenCode Go** | OpenCode: the OpenCode Go key in the same file |

A provider appears when its login is there. To add one, sign in with that agent as usual.

**It never renews or changes a login.** When one expires, its card keeps the last numbers, marked *Stale*, and tells you which agent to open. Using that agent once renews it.

## Your agents' home

By default it looks in **your own home folder**, where agents keep their files:

```text
~/.claude
~/.codex
~/.local/share/opencode
```

If your agents live in another folder, for example one shared with a container, point to the folder that **holds** these:

```bash
# when installing
curl -fsSL https://raw.githubusercontent.com/M0H4M3D-D3V/agwatch-macos/main/install.sh | bash -s -- --agents-home ~/path/to/agents-home

# any time later
agwatch-macos home ~/path/to/agents-home

# show the current one
agwatch-macos home
```

With another agents' home, it uses only the logins of that folder, never the ones of your own home.

If only one agent is somewhere else, set its folder in the [settings file](#settings).

## Commands

| Command | |
|---|---|
| `agwatch-macos try [FOLDER]` | Run from a temporary folder until Ctrl+C, then delete it |
| `agwatch-macos install [FOLDER]` | Add to the menu bar, now and at every login |
| `agwatch-macos home [FOLDER]` | Show or change the agents' home |
| `agwatch-macos check` | Refresh and print the limits in the terminal |
| `agwatch-macos panel` | Open the panel in your browser |
| `agwatch-macos start`, `stop` | Control the menu bar item |
| `agwatch-macos update` | Install the latest version, keep your settings |
| `agwatch-macos uninstall` | Remove it, keep settings and data |
| `agwatch-macos purge` | Remove it with settings and data |
| `agwatch-macos swiftbar` | Print in SwiftBar/xbar plugin format |

The command is linked in `~/.local/bin`. If your shell does not find it, add that folder to your `PATH`:

```bash
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
```

## Settings

Theme, menu bar style and refresh interval (5, 15, 30 or 60 minutes) are in the panel, behind the sliders button.

The rest is in `~/Library/Application Support/agwatch-macos/config`:

| Setting | |
|---|---|
| `AGENTS_HOME=~` | The agents' home |
| `CLAUDE_DIR`, `CODEX_DIR`, `OPENCODE_DATA_DIR` | One agent in a different folder |
| `HIDE_PROVIDERS=zai` | Leave out providers: `anthropic`, `openai`, `zai`, `opencode-go` |
| `KEYCHAIN=off` | Never look in the macOS Keychain |

## agwatch-macos or agwatch-cli?

| | agwatch-macos | [agwatch-cli](https://github.com/M0H4M3D-D3V/agwatch-cli) |
|---|---|---|
| Where | macOS menu bar | Terminal on macOS, Linux and Windows |
| Best for | Watching limits all day | Digging into usage: tools, shell commands, MCP servers |
| Limits login | The agents' own logins | Browser sign-in per provider |
| Needs | Nothing beyond macOS | Node.js 22+ |
| Costs | Same price list and calculation | Same price list and calculation |

They work side by side.

## Good to know

- **Refresh:** all providers are asked together, every 5 minutes. The refresh button asks them again at most once in 3 minutes. Within that time it updates local usage only.
- **Too many requests:** if a provider says so, it is left alone for 15 minutes.
- **Costs** are estimates at API prices, not what your subscription charges.
- **Unofficial:** only OpenCode Go documents its limits endpoint. The others can change without notice, and Claude can refuse requests from tools like this one. The card then says so and keeps the last numbers.
- This project is not affiliated with Anthropic, OpenAI, Z.AI or OpenCode.

## Privacy and security

- Agent files are only read, never changed.
- Each login goes only to its own provider, over HTTPS. It is never saved, logged or shown in the process list.
- Usage is counted from your local session logs and stays on this Mac.
- `install` copies the scripts to `~/Library/Application Support/agwatch-macos`. No administrator rights are needed.
- GitHub is contacted only when you install or run `agwatch-macos update`.

## Troubleshooting

| Problem | What to do |
|---|---|
| A provider is missing | Check `agwatch-macos home`, then sign in with that agent |
| *Login token expired* | Open that agent once |
| Claude is missing | Allow the Keychain request. After a refusal it asks again an hour later. |
| No icon | A full menu bar can hide it behind the notch. Try *Icon only*. Errors are in `~/Library/Application Support/agwatch-macos/error.log`. |

Still stuck? [Open an issue](https://github.com/M0H4M3D-D3V/agwatch-macos/issues) with your macOS version and that file. Never paste a login or token.

## Development

Requirements: macOS 11 or newer. Everything it runs on is part of macOS: `bash`, `perl`, `curl`, `sqlite3` and `osascript`.

```bash
python3 test/run.py            # limits, usage and logins against a local mock
python3 test/lifecycle.py      # try, install, home, update and purge
node test/menubar_logic.js     # menu bar logic
bash test/mac_smoke.sh         # starts the real menu bar item, macOS only
```

The tests use made-up logins and stay on your machine. How it works, and why, is in [docs/DESIGN.md](docs/DESIGN.md).

## License

[MIT](LICENSE)
