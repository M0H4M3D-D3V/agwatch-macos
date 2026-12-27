# How agwatch-macos works

## Parts

| File | Role |
|---|---|
| `agwatch-macos` | Commands, lock, install, trial, purge. Must stay bash 3.2 compatible. |
| `install.sh` | Downloads a release, checks its signature and runs its `install`. `update` uses it too. Holds the public release keys. |
| `lib/collect.pl` | Reads logs and logins, asks providers, writes the results. Core Perl modules only. |
| `lib/menubar.js` | Menu bar item and popover, run by `osascript -l JavaScript`. |
| `lib/pricing.json` | The price list that agwatch-cli ships as `data/pricing.json`. Copy it before a release. |
| `lib/panel.html` | The panel. Template: `"__DATA__"` is replaced with JSON. No network, strict CSP. |

One refresh: `menubar.js` starts `agwatch-macos collect`, that runs `collect.pl`, which writes the files below.
The host polls `title.txt` and reloads the page when its first line changes.

State folder: `~/Library/Application Support/agwatch-macos` when installed, `$TMPDIR/agwatch-macos-trial.*` for `try`.
`AGWATCH_MACOS_STATE` and `AGWATCH_MACOS_CONFIG` override it.

| File | Content |
|---|---|
| `config` | `KEY=value`, read as data and never executed. See `config.example`. |
| `usage.tsv` | Cache as plain text: file offsets and 31 days of events. Every line is checked. Anything unexpected and it is rebuilt from the logs. |
| `limits.json` | Last limits, when each provider was asked, prices of the models in use. Separate, so that a damaged usage cache never leads to more requests. |
| `data.json`, `panel.html`, `icon.png` | Results |
| `title.txt` | Line 1 time stamp, line 2 menu bar text, line 3 time of the next refresh, line 4 version that wrote it, then the hover text |
| `interval`, `theme`, `menubar` | Panel settings (`0/300/900/1800/3600`, 0 is off, `auto/dark/light`, `text/icon`) |
| `versions/`, `app` | Installed versions (this one and the one before), and the link to the one in use |
| `lock/`, `install.lock/`, `error.log` | Locks, launchd errors |

A new state file must also be added to `purge` in `agwatch-macos`. It deletes known names only.

## Decisions and why

- **Logins:** tokens the agents already saved, not browser cookies as in agwatch-cli.
- **Tokens are never renewed.** Refresh tokens rotate, so renewing here could sign the agent out. An expired login is
  not sent; the card says so and names the agent to use.
- **Tokens reach curl through stdin** (`curl -q -K -`), so they never show in `ps`. HTTPS only, no redirects followed.
- **An update never overwrites the version in use.** It is installed beside it, has to run once, and only then the `app`
  link is switched in one step. If the menu bar item does not stay up, the link, settings and login item go back.
- **Fixed tool paths and no settings from the shell**, so a program earlier in `PATH` or a proxy variable never sees a login.
- **The shipped code has no test switch.** `test/sandbox.py` patches a copy instead.
- **`ssh-keygen` checks signatures**, because every supported macOS has it. Nothing extra to install.
- **No `ObjC.registerSubclass` and no blocks in `menubar.js`.** People report hangs in osascript on recent macOS
  ([1](https://github.com/TOMOSIA-VIETNAM/open-pr/issues/152), [2](https://github.com/PeonPing/peon-ping/issues/589)).
  It runs its own `nextEvent` loop and recognises clicks by window number.
- **Page to host messages go through `document.title`** (`cmd:<n>:<command>`), because a message handler needs a subclass.
- **`Number()` around bridged integers:** osascript can return 64-bit integers as strings.
- **Popover state is read before the event.** The click itself can already close a transient popover.
- **The host exits with status 75 once a day** and launchd restarts it, to keep memory flat. Quit exits 0 and stays off.
- **Web data store is in memory only**, so no WebKit data is left on disk. That is why the theme is a state file.
- **One 3-minute floor for all providers** (`$FLOOR`), saved before the requests go out. Reports say Claude's endpoint
  does not tolerate more. The next refresh counts from the last provider check. HTTP 429 means 15 minutes of silence.
- **No interval below 5 minutes**, so that all providers stay on one schedule.
- **`install` copies the scripts.** A source folder can be shared with containers, so edits there must not run on the Mac
  until the next install. `try` does run the source folder.
- **Icon:** `collect.pl` draws an 18 pt gauge at 3x as a template PNG. It can be previewed on Linux and follows light and dark.
- **Provider states** (`describe` and `diagnose` in `collect.pl`): *quiet* ones are facts, such as not installed or no plan. They stay
  out of the menu bar and the count in the footer. *Warn* ones need a look or pass by themselves. Z.AI reports errors inside an HTTP 200 reply.
- **The menu bar shows the 5-hour window only**, so the numbers can be compared. `!` still warns about any limit.
- **After a reset nobody has asked about, a number is unknown, not 0%.**
- **Resources:** `nice`, only new log lines, one pass for all periods, `usage.tsv` rewritten at most every 30 minutes for small
  changes, no page load while the panel is closed, the host sleeps up to a minute, a 15-minute limit on every run.

## Providers

| id | Login | Request | Reply used |
|---|---|---|---|
| `anthropic` | `.claude/.credentials.json` or the Keychain: `claudeAiOauth.accessToken`, `expiresAt` (ms) | `api.anthropic.com/api/oauth/usage`, header `anthropic-beta: oauth-2025-04-20` | `limits[]` with `kind` (`session`, `weekly_all`, `weekly_scoped`), `percent`, `resets_at`, `scope.model.display_name`; else `five_hour`, `seven_day*` with `utilization` |
| `openai` | `.codex/auth.json`: `tokens.access_token`, `account_id`; else OpenCode's `openai` | `chatgpt.com/backend-api/wham/usage`, header `chatgpt-account-id` | `rate_limit.primary_window`, `secondary_window`; labelled by window length |
| `zai` | OpenCode `auth.json`: `zai-coding-plan.key` (or `zhipuai-coding-plan`) | `api.z.ai/api/monitor/usage/quota/limit` | `data.limits[]`: unit 3 = hours, unit 6 = weeks, `TIME_LIMIT` = monthly web tools |
| `opencode-go` | OpenCode `auth.json`: `opencode-go.key` | `opencode.ai/inference/go/v1/usage` | `usage.rolling`, `weekly`, `monthly` with `percent`, `resetsAt` |

- **Keychain:** Claude Code's item is `Claude Code-credentials`, plus `-` and the first 8 hex digits of the SHA-256 of the
  config folder when `CLAUDE_CONFIG_DIR` is set. The plain name is tried only for `~/.claude`, because another folder is
  another account. It is read when the file is missing or expired. A refusal is not repeated for an hour.
- Only [OpenCode Go](https://opencode.ai/docs/console/go/) documents its endpoint. The others come from public projects
  and from strings in Claude Code itself.
- Codex writes its limits into every session log. They are the fallback when the request fails or the login expired.
- **Claude may answer 429** to a user agent other than `claude-code/<version>`, according to
  [other projects](https://github.com/y1guo/claude-usage-swiftbar). This tool sends `agwatch-macos/<version>`. It does not
  pretend to be Claude Code.

## Local usage

- Logs are read by regular expressions from the last byte offset, because they run to gigabytes. First run a few seconds, then a fraction of one.
- **Claude** logs one API call on several lines with the same `message.id`: counted once, highest output wins.
- **Codex:** only `token_count` events are used; `token_usage_record` lines repeat them. An unchanged running total is a
  repeat. Cached tokens are part of the input there, so they are subtracted.
- **OpenCode:** `sqlite3` with `mode=ro&immutable=1`: no locks and no side files. Very recent calls can be missing while it runs.
- **Prices:** matching follows `src/services/model-pricing.ts` of agwatch-cli, so both tools show the same costs.

## Security

- Session files, logins and the OpenCode database can be written by agents, so they are untrusted input:
  escaped in the page, checked before they reach curl, never executed.
- The page can only send `refresh`, `quit`, `interval`, `theme` and `menubar`.
- State folder is mode 700 and its files 600.

## If something fails on the Mac

| Symptom | Look at |
|---|---|
| No icon | `error.log` in the state folder, or the terminal during `try`. `./agwatch-macos panel` shows the same panel in a browser. |
| Icon but no panel | Click handling in the event loop of `menubar.js` |
| Setting has no effect | `pageCommand()` in `menubar.js`: the command pattern must match what `panel.html` sends |
| Claude "rate limiting" | See Providers above. `HIDE_PROVIDERS=anthropic` hides it. |
| Fallback without the menu bar host | `./agwatch-macos swiftbar` prints SwiftBar/xbar format (that needs one of those apps) |
