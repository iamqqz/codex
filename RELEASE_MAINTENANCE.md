# Stable Release Maintenance

Distributable stable packages must be built from `custom/stable-<version>` only. Do not build a
stable package from `main`, `custom/integration`, a detached checkout, or an uncommitted worktree.

`scripts/build-codex-stable-release.ps1` enforces the release gate and refuses to continue unless:

- The current branch is `custom/stable-0.172.0`.
- The worktree is clean.
- `HEAD` descends from `rust-v0.172.0`.
- `origin/main` is not an ancestor of `HEAD`.
- The workspace package version is `0.172.0`.

Every package must carry a feature name or qqz build suffix, for example:

```text
0.172.0-stable.3d86e43b.elevatedutf8-bashguard-stablebase.qqz.3
```

The release script records the branch, source commit, base tag/commit, forbidden ref/commit, build
profile, binary hashes, and built-at timestamp in both `BUILD_INFO.txt` and
`BUILD_PROVENANCE.json`. A sidecar `<package>.provenance.json` records the archive hash.

Run the source gate without building:

```powershell
.\scripts\build-codex-stable-release.ps1 -VerifyOnly
```

Build and package:

```powershell
.\scripts\build-codex-stable-release.ps1 -Offline
```

Packages produced from `custom/integration` are test artifacts only and must never be deployed to
P15 or wkpc as stable releases.
