# Stable Release Maintenance

Distributable stable packages must be built from `custom/stable-<version>` only. Do not build a
stable package from `main`, `custom/integration`, a detached checkout, or an uncommitted worktree.

`scripts/update-codex-stable.ps1` is the normal release entry point. It:

- Fetches `rust-v<version>` from the configured upstream remote.
- Creates or switches to `custom/stable-<version>` and performs a `--no-ff` merge.
- Stops with exit code 2 when conflicts need manual resolution and resumes with `-Resume`.
- Updates the workspace and CLI versions, refreshes `Cargo.lock`, and commits only release metadata.
- Builds from a verified official Windows x64 package, then deploys to P15 and wkpc.

Use the complete flow:

```powershell
.\scripts\update-codex-stable.ps1 -Version 0.175.0 -Offline
```

If a merge conflict is reported, resolve the listed files, stage them, and rerun:

```powershell
.\scripts\update-codex-stable.ps1 -Version 0.175.0 -Offline -Resume
```

`scripts/build-codex-stable-release.ps1` enforces the release gate and refuses to continue unless:

- The current branch is `custom/stable-<workspace version>`.
- The worktree is clean.
- `HEAD` descends from `rust-v<workspace version>`.
- `origin/main` is not an ancestor of `HEAD`.
- The workspace metadata and requested release version agree.

Every package must carry a feature name or qqz build suffix, for example:

```text
<version>-stable.<base-commit>.elevatedutf8-bashguard-vimime.qqz.<build>
```

The release script records the branch, source commit, base tag/commit, forbidden ref/commit, build
profile, binary hashes, and built-at timestamp in both `BUILD_INFO.txt` and
`BUILD_PROVENANCE.json`. A sidecar `<package>.provenance.json` records the archive hash.

Run the source gate without building by supplying or deriving the release inputs:

```powershell
.\scripts\build-codex-stable-release.ps1 `
  -BasePackage .\dist\codex-qqz-stable-0.175.0-<base-commit>-full.zip `
  -VerifyOnly
```

Build and package:

```powershell
.\scripts\build-codex-stable-release.ps1 `
  -BasePackage .\dist\codex-qqz-stable-0.175.0-<base-commit>-full.zip `
  -Offline
```

Packages produced from `custom/integration` are test artifacts only and must never be deployed to
P15 or wkpc as stable releases.
