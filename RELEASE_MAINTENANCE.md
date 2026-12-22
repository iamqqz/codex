# Stable Release Maintenance

Distributable stable packages must be built from the long-lived `custom/main` branch only. Do not
build a stable package from `main`, `custom/integration`, a detached checkout, or an uncommitted
worktree.

`scripts/update-codex-stable.ps1` is the normal release entry point. It:

- Fetches `rust-v<version>` from the configured upstream remote.
- Switches to the long-lived `custom/main` branch and performs a `--no-ff` merge with the official
  stable tag.
- Stops with exit code 2 when conflicts need manual resolution and resumes with `-Resume`.
- Updates the workspace and CLI versions, refreshes `Cargo.lock`, and commits only release metadata.
- Builds from a verified official Windows x64 package and publishes a local preview named
  `codexp` by default.
- Updates the formal `codex` installation and remote hosts only through explicit deployment
  options.

Use the complete flow:

```powershell
.\scripts\update-codex-stable.ps1 -Version 0.175.0 -Offline
```

If a merge conflict is reported, resolve the listed files, stage them, and rerun:

```powershell
.\scripts\update-codex-stable.ps1 -Version 0.175.0 -Offline -Resume
```

`scripts/build-codex-stable-release.ps1` enforces the release gate and refuses to continue unless:

- The current branch is `custom/main`.
- The worktree is clean.
- `HEAD` descends from `rust-v<workspace version>`.
- `origin/custom/integration` is not an ancestor of `HEAD`.
- The workspace metadata and requested release version agree.

Every package must carry a feature name or qqz build suffix, for example:

```text
<version>-stable.<base-commit>.elevatedutf8-bashguard-vimime-imestatus.qqz.<build>
```

The distributable ZIP uses a shorter filename:

```text
codex-qqz-<version>-qqz<build>-<yyyymmdd>.zip
```

The full feature name, upstream base commit, and source commit remain in the package's
`BUILD_PROVENANCE.json`, sidecar provenance file, and deployment manifest, so shortening the
filename does not remove traceability. The official base package keeps its original
`codex-qqz-stable-...-full.zip` name.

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

## Branch and Artifact Lifecycle

`custom/main` is the single long-lived maintenance branch. Custom features are committed or merged
into it, and each official stable release is merged into the same branch as a versioned
synchronization point. Version numbers belong in official tags, package provenance, and release
tags, not in the long-lived branch name.

Release builds must clean up after themselves:

- Cargo build output, temporary files, and package staging stay under a per-run directory in
  `dist/ops/temp`.
- A successful or failed release removes that per-run directory in a `finally` block.
- The default release build does not retain
  `codex-rs/target-cargo-home/stable-release-target`.
- Passing an explicit `-TargetDir` to `build-codex-stable-release.ps1` is an opt-in persistent
  build cache owned by the caller; the default per-run target directory is always removed.
- Entries left in `dist/ops/temp` by an interrupted process are removed by the next release run
  after 12 hours.
- When the workspace version changes, the update flow clears `codex-rs/target/debug`,
  `codex-rs/target/release`, and the legacy `stable-release-target` directory before rebuilding.
- `just clean-build-caches` applies the same disposable-output cleanup during ordinary
  development.
- Published ZIP files, provenance files, deployment manifests, and the Cargo `git`/`registry`
  dependency cache are intentional outputs and are not treated as temporary files.

## Local Preview

Every stable update publishes an isolated preview command named `codexp` before any remote
deployment. The preview lives under the current user's local application data, has its own
versioned release directory and `current` junction, and does not change the formal `codex`
installation. The preview publisher maintains a stable `bin\codexp.exe` command outside the
versioned release directory and adds only that command directory to the user `PATH`. The preview
package's bundled `codex.exe` therefore cannot shadow the formal `codex` command. Republishing
removes the older preview `current\bin` entry from the user `PATH`.

The normal update flow already invokes the preview publisher. To republish an existing release
manifest without rebuilding:

```powershell
.\scripts\publish-codex-preview.ps1 `
  -ManifestPath .\dist\ops\deploy-custom-stable-<release>.json `
  -Name codexp
```

Open a new terminal after the first publication, then run:

```powershell
codexp --version
codexp
```

Keep the preview assigned to `codexp` until the user has tried and accepted it. After acceptance,
remote deployment must be requested explicitly:

```powershell
.\scripts\update-codex-stable.ps1 `
  -Version <version> `
  -BuildNumber <build> `
  -DeployTargets P15,Wkpc
```
