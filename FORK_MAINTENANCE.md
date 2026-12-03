# Fork Maintenance

Last verified: 2026-12-03

## Version Baseline

- Official development branch: `main`
- Verified official `main`: `8b2a4a40a9fd10b7371ceaaf4d9b3d2cdcdef4df`
- Latest stable release: `0.173.0`
- Stable tag: `rust-v0.173.0` (annotated tag `1920a249`, release commit `fcff6f63`)
- Latest alpha last observed: `0.174.0-alpha.9` on 2026-11-30
- Installed `codex` CLI on P15 and wkpc: `0.173.0-elevatedutf8-bashguard-vimime.qqz.1`

`main` is the correct branch for tracking new features. The release tag is the reproducible
baseline for a stable-version fork, but it trails ongoing development and is not the branch to use
when continuously syncing upstream.

## Recommended Layout

Keep upstream history isolated from fork-specific work:

| Ref | Purpose |
| --- | --- |
| `main` | Exact mirror of `openai/codex` `main`; no custom commits |
| `custom/windows-output-encoding` | Windows UTF-8/code-page streaming fixes |
| `custom/vim-mode-visuals` | Distinct Vim mode presentation |
| `custom/integration` | Optional integration branch containing both patch sets |

Create a short topic branch for each upstreamable fix. Rebase those branches onto the new upstream
`main` after each sync. Use `custom/integration` only for local builds when multiple patches should
be tested together.

### Stable release provenance

Never publish a stable package built from `main`, `custom/integration`, a detached checkout, or an
uncommitted worktree. A stable package must be built from the matching `custom/stable-<version>`
branch after confirming that the release tag is an ancestor and `origin/main` is not.

The stable branch contains `scripts/build-codex-stable-release.ps1`, which enforces these checks,
requires a clean worktree, records the actual source commit and base tag in the package, and rejects
package versions that do not contain a feature name or qqz build suffix. The old
`package-codex-imefix.ps1` workflow is not a stable-release entry point.

Packages from `custom/integration` are test artifacts only. They must not be deployed to P15 or
wkpc as stable releases.

## First-Time Remote Setup

```powershell
git remote add upstream https://github.com/openai/codex.git
git fetch upstream --prune --tags
```

The fork remains `origin`. `upstream` is read-only and always points at OpenAI's repository.

### CNB fallback mirror

The private CNB mirror is kept as a fallback for periods when GitHub is unreachable from the local
workstation:

```powershell
git remote add cnb https://cnb.cool/halvyet/dev/codex.git
```

As of 2026-12-03 all local branches, `custom/stable-0.173.0`, and the `rust-v0.173.0` tag have
been pushed to CNB. CNB does
not currently pull updates from GitHub automatically; it updates only after a local push from this
repository:

```powershell
git fetch origin-ssh --prune --tags
git push cnb --all
git push cnb --tags
```

The CNB remote is a mirror, not a replacement for `origin` or `upstream`. Stable release provenance
continues to come from `origin-ssh/custom/stable-<version>` and the release gate script.

## Routine Sync

```powershell
git switch main
git fetch origin --prune
git fetch upstream --prune --tags
git merge --ff-only upstream/main
git push origin main
```

Then rebase each custom topic branch:

```powershell
git switch custom/windows-output-encoding
git rebase main

git switch custom/vim-mode-visuals
git rebase main
```

Resolve conflicts on the topic branch, rerun targeted tests, and push with an explicit lease:

```powershell
git push --force-with-lease origin custom/windows-output-encoding
git push --force-with-lease origin custom/vim-mode-visuals
```

## Version Check

Check the official branch, stable tag, npm release, and local binary together:

```powershell
git ls-remote --symref https://github.com/openai/codex.git refs/heads/main
git ls-remote --tags --refs https://github.com/openai/codex.git "refs/tags/rust-v*"
npm view "@openai/codex" version dist-tags
codex --version
```

## Optional Vim IME Switching

Codex can reuse the existing `faqiao.exe` daemon to follow the same input-method convention as the
local Neovim setup:

- Leaving Insert captures the current `zh`/`en` mode and switches Normal to English.
- Entering Insert restores the captured mode.
- Turning Vim mode off restores the captured mode.

The feature is opt-in so Codex starts normally when the daemon is unavailable. Set the environment
variables before starting Codex:

```powershell
$env:CODEX_VIM_IME_SWITCH = "1"
$env:CODEX_VIM_IME_HOST = "127.0.0.1" # optional
$env:CODEX_VIM_IME_PORT = "41234"     # optional
$env:CODEX_VIM_IME_TOKEN = ""         # only when the daemon uses a token
codex
```

The daemon's `foreground_whitelist` must include `windowsterminal.exe`, `conhost.exe`, or the
terminal executable that owns the active Codex window.

## Build Profiles

Use the standard release profile for distributable builds:

```powershell
cargo build --locked --release -p codex-cli --bin codex
```

Use `quick-release` for local iteration. It disables LTO, strips symbols, uses 16 codegen units,
and targets optimization level 2:

```powershell
cargo build --locked --profile quick-release -p codex-cli --bin codex
```

Standard release binaries land in `target/release/codex.exe`; quick-release binaries land in
`target/quick-release/codex.exe`.

## Current Local Artifact

- Package: `dist/codex-qqz-stable-0.173.0-fcff6f63-elevatedutf8-bashguard-vimime-qqz1-20261203-full.zip`
- Package size: 215,199,549 bytes
- Package SHA-256: `F0A084155AB5829BE7D1DF7A094FB0334B2B5C1DA2F4DBD14F5FFA2920869C1E`
- Source baseline: `rust-v0.173.0@fcff6f63` plus `custom/stable-0.173.0@01eaf722`
- Built: 2026-12-03 with the standard `release` profile
- `bin/codex.exe` SHA-256: `14471307D08286BCCEC346E7B7B5DBA20815E44AFD0669D104D9D1F6AC276680`
- `bin/codex-exec-server.exe` SHA-256: `7E5E7C41914D84F1B53BD0CF9329C9DBFC1FB49275323031313EF318172BB0C5`
- Verified installed on P15 and wkpc with matching package metadata and binary hashes.

The package binary can be run directly after extraction:

```powershell
New-Item -ItemType Directory -Force E:\github\codex_qqz\dist\stable-173-check | Out-Null
tar -xf E:\github\codex_qqz\dist\codex-qqz-stable-0.173.0-fcff6f63-elevatedutf8-bashguard-vimime-qqz1-20261203-full.zip -C E:\github\codex_qqz\dist\stable-173-check
E:\github\codex_qqz\dist\stable-173-check\bin\codex.exe --version
```

For an npm installation, the JavaScript launcher resolves the native executable from
`@openai/codex-win32-x64` (`vendor/x86_64-pc-windows-msvc/bin/codex.exe`). Back up that file before
replacing only the executable; do not edit `bin/codex.js`. For the standalone installation on this
machine, the equivalent target is:

```text
C:\Users\qiaozhu\AppData\Local\Programs\OpenAI\Codex\bin\codex.exe
```
