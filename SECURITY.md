# Security

## Report a problem

Please use [private reporting](https://github.com/M0H4M3D-D3V/agwatch-macos/security/advisories/new), not a public issue. Never include a login or token.

The latest release gets fixes. Older ones do not.

## What it contacts

| When | Address |
|---|---|
| Every refresh, only for providers you use | `api.anthropic.com`, `chatgpt.com`, `api.z.ai` or `open.bigmodel.cn`, `opencode.ai` |
| Only when you install or run `update` | `github.com` and its download servers |

Each provider gets its own login and nothing about your sessions. Redirects are not followed. Proxy, certificate and `curl` settings of your shell are ignored for these requests. Installing and updating does use a proxy you have set; the signature protects the download either way.

## What it stores

Everything is in `~/Library/Application Support/agwatch-macos`, readable only by you: settings, limits, and 31 days of usage: numbers, model and project names, and the paths and ids of your session files. No logins and no prompts. `agwatch-macos purge` deletes it.

## How releases are protected

- Every release is signed with a key that is neither in this repository nor on GitHub. `install.sh` and `update` check the signature before anything is unpacked or run.
- From 1.1.0 on, an installed copy checks updates with the public key it already has, so a changed repository or GitHub account cannot push an update to you. Version 1.0.0 cannot check signatures yet: its first update is the last unsigned one.
- `update` never runs by itself, never goes back to an older version unless you ask for it, and keeps the version you have if anything fails.

**Limits:** your first installation has no earlier key to compare with, so it relies on GitHub, HTTPS and this repository being in the right hands. You can [check it yourself](README.md#check-it-before-you-run-it). A signature shows who published a release, not that it is free of mistakes. And no file permission protects you from other harmful software that already runs under your user.
