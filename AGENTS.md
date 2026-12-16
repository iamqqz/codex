# Repository Guidelines

## Project Structure & Module Organization

Rust crates live in `codex-rs/<crate>/`; start at `codex-rs/Cargo.toml`. The npm
launcher is `codex-cli/`, SDKs are `sdk/typescript/` and `sdk/python/`, and
documentation is `docs/`; TUI assets are `codex-rs/tui/assets/`. Shared
automation lives in `scripts/`, `tools/`, `.github/`, and root Bazel files.
Keep tests beside their code or in a crate's `tests/` directory.

## Build, Test, and Development Commands

Follow the versions pinned by `codex-rs/rust-toolchain.toml`, `.nvmrc`, and
`package.json`.

```powershell
just install                         # Fetch dependencies and check the toolchain
just codex -- "explain this module" # Build and run the CLI
just test -p codex-tui               # Run focused Rust tests
just test                            # Run all Rust tests
just fmt                             # Format repository sources
just fmt-check                       # Verify formatting
just clippy -p codex-tui             # Lint one Rust crate
just bazel-test                      # Run the Bazel suite
```

For TypeScript, run `pnpm install --frozen-lockfile`, then execute `build`,
`test`, or `lint` with
`pnpm -r --filter ./sdk/typescript run <script>`. For Python, from
`sdk/python`, run `uv sync --only-group dev --frozen`, then
`uv run --only-group dev --frozen --no-sync pytest`.

## Coding Style & Naming Conventions

Rust uses the 2024 edition, rustfmt, four spaces, and one import per item. Use
`codex-<feature>` crate names, `snake_case` modules/functions, and
`PascalCase` types. TypeScript uses strict checking, two-space Prettier
formatting, and ESLint; use `camelCase` values and `PascalCase` types. Python
targets 3.10 and uses four spaces with Ruff at 100 characters. Format Bazel
with the repository formatter. Regenerate schemas with the relevant
`just write-*` recipe rather than editing generated files.

## Testing Guidelines

Rust uses nextest, TypeScript uses Jest, and Python uses pytest. Name
TypeScript tests `*.test.ts` and Python tests `test_*.py`. Add regression tests
for behavior changes and run focused suites first; avoid `--all-features` for
routine Rust runs. No global coverage threshold exists, but the TypeScript SDK
provides a `coverage` script.

## Commit & Pull Request Guidelines

Upstream commits use concise, sentence-case imperative subjects with
squash-merge PR numbers, such as
`Fix JSON-RPC response matching (#66830)`. Keep commits scoped and explain
motivation and tests for nontrivial changes.

Upstream does not accept external code pull requests. Report bugs through
issues with reproduction steps, expected and actual behavior, environment
details, and sanitized logs. Internal pull requests should explain motivation
and scope, link issues, list verification commands, and include screenshots or
terminal captures for TUI changes. Confirm Bazel, Rust, SDK, formatting, and
spellcheck checks pass; follow `SECURITY.md` for vulnerabilities.
