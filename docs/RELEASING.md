# Releasing

A release needs a signature made with the release key. Installed copies accept only files signed with a key they
already know, and the release workflow checks that the previous release would accept the new one. New users have no
earlier copy to compare with, so for them this repository has to be in the right hands.

## The signing key

```bash
ssh-keygen -t ed25519 -C "agwatch-macos release" -f ~/.ssh/agwatch-macos-release
```

The private half never goes into this repository or to GitHub. Whoever has it can sign releases, so the fewer places
and programs can read it, the better. The public half (`.pub`) goes into `RELEASE_KEYS` in `install.sh`, without the
comment. Keep a backup of the private half: without it, installed copies cannot be updated.

## Each release

1. Update `VERSION` and `CHANGELOG.md`, copy the current `lib/pricing.json` from agwatch-cli, run the tests, commit.
2. Build: `python3 scripts/build-release.py` writes `release/agwatch-macos-VERSION.tar`. The same commit always gives the
   same bytes.
3. After the owner has reviewed the commit, sign the file:

   ```bash
   ssh-keygen -Y sign -f ~/.ssh/agwatch-macos-release -n agwatch-macos release/agwatch-macos-VERSION.tar
   ```

4. Commit `release/agwatch-macos-VERSION.tar.sig`, tag `vVERSION`, push both.
5. GitHub runs all tests, rebuilds the file, checks the signature and publishes. Without a valid signature it stops.

## Changing or losing the key

`RELEASE_KEYS` takes several keys, one per line. To change the key, add the new one in a release signed with the old one,
then remove the old one in a later release. `update` goes straight to the latest release, so whoever skipped the one in
between gets "the signature is wrong" and has to install that one first: `AGWATCH_MACOS_VERSION=x.y.z agwatch-macos update`. If the key is stolen, do that at once and publish a security advisory. If it
is lost, users have to install again from the README.
