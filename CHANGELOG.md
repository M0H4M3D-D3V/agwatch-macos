# Changelog

## 1.2.0

- Providers you do not use are shown as what they are, not as errors: *Not installed*, *Not signed in*, *Not set up* or *No plan*. Real problems say what is wrong and what to do, for example *Sign-in expired*, *Offline* or *Paused*.
- The menu bar always shows the 5-hour window of each provider. Hover over it to see every limit.
- Automatic refresh can be switched off in the settings.
- Lighter in the background: low priority, far fewer disk writes while an agent works, no page updates while the panel is closed, and it sleeps until the next refresh.
- Extremely long log lines are skipped, and a refresh that hangs is stopped.

## 1.1.0

Security and safer updates. Coming from 1.0.0, this update itself is not checked yet, because 1.0.0 cannot do that. All later ones are.

- Releases are signed. `install.sh` and `update` check the signature before anything is unpacked or run.
- `update` shows both versions and asks first. If an update fails or is interrupted, the version you had stays.
- Hidden providers: their logins are no longer read, and the Keychain is not asked.
- Only macOS's own `curl`, `sqlite3` and `security` are used, whatever is in your `PATH`. Proxy and certificate settings of the shell are ignored.
- The usage cache is plain text now. The old one is deleted and rebuilt from your session logs.
- Oversized replies from a provider are dropped. The test switch is gone from the shipped code.
- Damaged or unexpected data in a log, login file or reply can no longer stop the refresh or empty the panel.
- Project names in any alphabet are shown correctly. Settings of your own `sqlite3` no longer hide OpenCode usage.
- `home` reports a failure instead of silently keeping the old folder.
- Clearer Keychain advice in the README, and a SECURITY.md.

## 1.0.0

First release.

- Limits of Anthropic, OpenAI, Z.AI and OpenCode Go in the macOS menu bar, with reset times
- Uses the logins of Claude Code, Codex and OpenCode, including the macOS Keychain. No sign-in of its own.
- Your own home folder by default, or any other agents' home
- Local usage by agent, model and project, with the price list of agwatch-cli
- Gauge icon with or without percentages, light and dark theme
- `try` runs it without installing, `update` gets the latest version
