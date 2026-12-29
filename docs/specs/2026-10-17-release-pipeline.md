# Release pipeline for prebuilt modules

Status: implemented
Date: 2026-10-17

## Purpose

Packages built on emrs are to be installable without a Rust toolchain. This
spec covers the producing half: a module author tags a release and gets one
tested binary per platform plus a checksum file, attached to the GitHub
release, in a layout an installer can rely on. The consuming half, the Elisp
installer `emrs-install.el`, is a separate spec that follows this one; the
decisions it depends on are in ADR 0004 and ADR 0006.

Success:

- `cargo emacs package` turns a module crate into
  `<name>-module-<platform>.<ext>` for the host or a given target.
- A module repository adds a short workflow that calls emrs's reusable
  workflow. A pushed tag `v<version>` then produces the release assets for
  four platforms, each tested in Emacs with `--module-assertions`, and
  `SHA256SUMS`.
- emrs's own CI runs that workflow on the examples `echo` and `grep`
  without publishing.

## Scope

In:

- The release asset contract (ADR 0004): tag, file names, platform names,
  `SHA256SUMS`.
- The subcommand `cargo emacs package`.
- The reusable workflow `.github/workflows/module-release.yml`.
- A workflow in emrs that runs it on `examples/echo` and `examples/grep`
  as a dry run.
- README and architecture updates.

Out:

- The installer `emrs-install.el` (next spec).
- Moving quarry to the pipeline. That happens in quarry's repository after
  both specs.
- Signing assets, notarizing macOS binaries, hosts other than GitHub in the
  workflow (the contract itself is host-neutral).
- The subcommands `test` and `release`, and publishing `cargo-emacs` to
  crates.io; they stay in the backlog.
- Windows targets other than `x86_64-pc-windows-msvc` and Linux targets other
  than glibc in the workflow.

## Design

### Release asset contract

The reasons are in [ADR 0004](../decisions/0004-release-assets-per-exact-version.md).

- **Version.** `<version>` is the `version` of the module crate in
  `Cargo.toml`, the value the module reports as `:version` in
  `<name>--emrs-info`. The release tag is `v<version>`.
- **Location.** The assets of a release are at
  `<base>/v<version>/<file>`. For GitHub, `<base>` is
  `https://github.com/<owner>/<repo>/releases/download`.
- **Asset.** `<name>-module-<platform>.<ext>`: the raw library, where `<name>`
  is the module name (as for `cargo emacs build`, ADR 0002) and `<ext>` is the
  extension Cargo produced (`so`, `dylib`, `dll`).
- **Platforms.** The name depends on the target triple. For zigbuild the
  glibc suffix is ignored, so `x86_64-unknown-linux-gnu.2.28` maps like
  `x86_64-unknown-linux-gnu`. macOS x86_64 is not a release platform
  ([ADR 0007](../decisions/0007-no-release-builds-for-intel-macs.md)).

  | Platform | Target triple(s) | Built by the workflow on | Tested by the workflow on |
  |---|---|---|---|
  | `linux-x86_64` | `x86_64-unknown-linux-gnu` | `ubuntu-latest`, zigbuild, glibc 2.28 | `ubuntu-latest` |
  | `linux-aarch64` | `aarch64-unknown-linux-gnu` | `ubuntu-latest`, zigbuild, glibc 2.28 | `ubuntu-24.04-arm` |
  | `macos-aarch64` | `aarch64-apple-darwin` | `macos-latest` | `macos-latest` |
  | `windows-x86_64` | `x86_64-pc-windows-msvc` (also `x86_64-pc-windows-gnu` for `package`) | `windows-latest` (MSVC) | `windows-latest` |

- **Checksums.** `SHA256SUMS` in the release, in the output format of
  `sha256sum` (`<64 lowercase hex>  <file>`, two spaces), one line per asset,
  sorted by file name.

The installer spec maps Emacs's `system-configuration` to the same platform
names.

### `cargo emacs package`

```text
cargo emacs package [--dir <path>] [--platform <name>] [--zigbuild] [<cargo build options>...]
```

It shares the argument handling, `cargo metadata` step, artifact selection,
name resolution and copy-by-rename of `build`
([spec of 2026-10-11](2026-10-11-cargo-emacs-build.md)), with these
differences:

1. **Own options.** `--dir` as for `build`. `--platform <name>` or
   `--platform=<name>` sets the platform name. `--zigbuild` runs
   `cargo zigbuild` instead of `cargo build`. All three are removed before
   the options are passed to Cargo.
2. **Profile.** If the passed options contain neither `--release`, `-r` nor
   `--profile` (in any of its forms), the tool adds `--release`.
3. **Platform.** Determined before the build. Without `--platform`, the
   triple is the value of `--target` (either form) if given, otherwise the
   `host:` line of `rustc -vV` (`RUSTC` if set, otherwise `rustc`). A
   trailing suffix of `.` followed by digits and dots is removed, then the
   triple is looked up in the table above. `--platform` must be non-empty
   and contain only `a`–`z`, `0`–`9`, `-` and `_`.
4. **Destination.** `<dir>/<name>-module-<platform>.<ext>`. `<dir>` defaults
   to `<target-directory>/emacs/dist`.
5. **Output.** The absolute path of each written file on standard output,
   one per line, as with `build`.

The tool does not write `SHA256SUMS`; the workflow does, and an author who
releases by hand runs `sha256sum` (README).

`cargo emacs --help` lists `package` next to `build`, and
`cargo emacs package --help` describes its options.

### Reusable workflow

`.github/workflows/module-release.yml`, triggered by `workflow_call`. A
module repository uses it like this (README):

```yaml
name: Release
on:
  push:
    tags: ["v*"]
  workflow_dispatch:
permissions:
  contents: write
jobs:
  release:
    uses: tohammer/emrs/.github/workflows/module-release.yml@master
    with:
      package: quarry
      publish: ${{ startsWith(github.ref, 'refs/tags/v') }}
```

Inputs:

| Input | Type, default | Meaning |
|---|---|---|
| `package` | string, `""` | Cargo package of the module, passed as `-p`. Empty: the package in `working-directory` |
| `packages` | string (JSON array), `""` | Cargo packages of several modules, released together; instead of `package` |
| `working-directory` | string, `"."` | Directory of the caller's repository where Cargo runs |
| `platforms` | string (JSON array), all four | Platforms to build, test and publish |
| `emacs-versions` | string (JSON array), `["30.1", "31.1"]` | Emacs versions for the tests on Linux and macOS. Windows is tested with 30.1 only |
| `test-command` | string, `""` | Bash command that tests one asset, run after the smoke test; empty runs the smoke test only |
| `publish` | boolean, `false` | Upload to the GitHub release of the tag |
| `cargo-emacs` | string, `"master"` | Where `cargo-emacs` comes from: a git ref of the emrs repository, or `path:<dir>` for a directory in the caller's checkout |
| `rust-toolchain` | string, `"stable"` | Rust toolchain for the builds and the test jobs |

A call releases the modules of `packages`, or the one of `package` or
`working-directory`. All modules of a call have one version, so one tag, and
one release with one `SHA256SUMS`. A repository with several modules releases
them with one call:

```yaml
    with:
      packages: '["foo", "foo-extras"]'
```

Jobs:

1. **`prepare`** (Ubuntu). Checks out the caller's repository and reads the
   versions and module names of the packages with `cargo metadata`. Setting
   both `package` and `packages` fails, as does a `packages` that is not a
   non-empty JSON array of distinct, non-empty names, an unknown package,
   packages with differing versions (also without `publish`) or two packages
   with the same module name. With `publish` true, the workflow ref must be
   the tag `v<version>`; otherwise the job fails with a message that names
   both. `platforms` must be a non-empty JSON array of distinct names from
   the table. It outputs the version, the matrices and a random prefix for
   the call's artifact names.
2. **`build`** (one job per module and platform in `platforms`, on the
   runner from the table). Installs the toolchain and its target, `cargo-emacs` as `cargo-emacs`
   says, and for Linux pinned versions of zig and `cargo-zigbuild`. Runs
   `cargo emacs package --target <triple> [-p <package>] --dir $RUNNER_TEMP/dist`, with
   `--zigbuild` and the triple `<triple>.2.28` on Linux, and with `--locked`
   if the workspace has a `Cargo.lock`, so that all platforms build the same
   dependencies. The run must produce
   exactly one file. On Linux, the highest `GLIBC_` symbol version that
   `readelf --dyn-syms -W` reports for the file must be at most 2.28
   ([ADR 0005](../decisions/0005-linux-builds-with-zigbuild-against-glibc-2-28.md)).
   The file is uploaded as the workflow artifact
   `module-<id>-<package>-<platform>`, where `<id>` is the call's prefix, so
   that several calls in one run do not collide.
3. **`test`** (one job per module, platform and Emacs version, on the test
   runner from the table). Checks out the caller's repository, downloads the
   artifact of its module and platform, sets up Emacs (`purcell/setup-emacs`, and
   `jcs090218/setup-emacs-windows` on Windows), installs the Rust toolchain
   `rust-toolchain` (no extra target), and copies the asset to a new
   directory as `<name>-module.<ext>`, with `<name>` taken from the asset's
   file name. It exports `EMRS_MODULE_FILE` (that copy), `EMRS_MODULE_DIR`
   (its directory), `EMRS_MODULE_NAME`, `EMRS_MODULE_VERSION` and
   `EMRS_EL_DIR`.

   `EMRS_EL_DIR` is the `elisp/` directory next to the crate directory of
   the `emrs` package the module depends on, found with `cargo metadata` in
   `working-directory` (in the emrs repository, `emrs/` and `elisp/` are
   siblings), so a test
   loads the `emrs.el` that matches the module. It is empty if that
   directory has no `emrs.el`. The toolchain is there so that a
   `test-command` can run `cargo` (for example `cargo metadata` or Rust
   tests); it must not rebuild the module, since the asset is what is under
   test.

   Then the job runs the smoke test: `emacs --batch --module-assertions`
   loads the file with `module-load` and fails unless `<name>--emrs-info`
   returns `:module` equal to `<name>` and `:version` equal to the version.
   If `test-command` is not empty, the job runs it next, with Bash in
   `working-directory`.
   With one module the jobs are named `Build <platform>` and `Test <platform>
   with Emacs <version>`; with several, the package comes before the
   platform.
4. **`publish`** (Ubuntu, only with `publish` true, after every `test` job
   passed). Downloads the assets of this call, writes `SHA256SUMS` over them
   with `sha256sum`. If the release of the tag already exists, it fails
   before changing anything when the release has a file the call does not
   have: one listed in its `SHA256SUMS`, or an asset named
   `<name>-module-<platform>.<ext>` for a platform of the table, listed or
   not. A `SHA256SUMS` that a failed upload left (asset state other than
   `uploaded`) is not read. Other assets do not count. Otherwise it creates the release for the tag if it does not exist (title
   `v<version>`, no notes, as a draft, and as a prerelease if the version
   contains `-`), uploads the assets and `SHA256SUMS` with
   `gh release upload --clobber`, and publishes a release it created only
   after the upload. The draft carries a mark in its notes, an HTML comment
   that is removed when it is published, so that rerunning a failed job
   publishes it as well. A release the author created beforehand,
   with notes or as a draft, is kept and gets the files. Publish jobs of one
   ref run one at a time, and waiting ones queue (`concurrency` with
   `queue: max`).

Actions of GitHub (`actions/*`) are pinned to a major version, all others to
a commit. Only `publish` keeps the caller's token; `prepare`, `build` and
`test`, which run the module's build scripts and tests, request
`contents: read`, and no checkout keeps credentials. Every input reaches a
shell through an environment variable, not through `${{ }}` in the script.

### Dry run in emrs

`.github/workflows/release-check.yml` calls the reusable workflow with
`packages: '["echo-rs", "grep-rs"]'`, `cargo-emacs: path:cargo-emacs`,
`publish: false` and a `test-command` that chooses by `EMRS_MODULE_NAME`,
loads `emrs.el` from `EMRS_EL_DIR` and the module from `EMRS_MODULE_DIR`, and
checks one `emrs-call-sync` round trip of the echo service or one
`emrs-call-stream-sync` search of the grep service.
A second call in the same run builds and smoke-tests `echo-rs` alone, through
`package`, on linux-x86_64.
It runs on pull requests and on pushes to `master` that change
`cargo-emacs/`, `emrs/`, `examples/echo/`, `examples/grep/`, `elisp/`, the
workspace's `Cargo.toml` or `Cargo.lock`, or either workflow file, and on
`workflow_dispatch`. It is a separate workflow, so the regular CI keeps its
duration.

## Error handling

`cargo emacs package` follows the rules and exit statuses of `build`, plus:

| Situation | Behaviour |
|---|---|
| The triple is not in the table and `--platform` is not given | Message naming the triple and `--platform`; exit status 1; nothing is built |
| `--platform` without a value, or with characters outside the allowed set | Usage message, exit status 2 |
| `rustc -vV` fails or has no `host:` line | Message with the error; exit status 1 |
| The platform was derived (no `--platform`), but a library lies in `<target-dir>/<triple>/<profile>/` with a triple of another platform, because Cargo took the target from `CARGO_BUILD_TARGET` or its configuration | Message naming both platforms and `--target`; exit status 1; nothing is installed |
| The platform was derived, but a library lies neither in `<target-dir>/<profile>/`, where Cargo builds for the host, nor below a triple of the table | Message naming the triple and `--platform`; exit status 1; nothing is installed |
| `--zigbuild` and `cargo zigbuild` is not installed | Cargo's error is shown; exit with its status |

In the workflow, every failure fails the run, and with `publish` true nothing
is uploaded unless all builds and tests passed:

| Situation | Behaviour |
|---|---|
| Tag and crate version differ | `prepare` fails with both values |
| `package` and `packages` are both set, or `packages` is not a non-empty array of distinct, non-empty strings | `prepare` fails |
| A package is not in the workspace | `prepare` fails and names it |
| The packages have differing versions | `prepare` fails and names packages and versions |
| Two packages have the same module name | `prepare` fails and names them |
| The release has a module file, or its `SHA256SUMS` lists a file, that the call does not have | `publish` fails before it changes anything; the message points to `packages` and to deleting a draft left by an earlier attempt |
| A platform in `platforms` is not in the table | `prepare` fails and names it |
| `platforms` is empty, not an array of strings, or has duplicates | `prepare` fails and shows the value |
| A build produces no file or more than one | `build` fails; the message points to `package` |
| The repository's `Cargo.lock` does not match its manifests | `build` fails with Cargo's error |
| A Linux library needs glibc newer than 2.28 | `build` fails and names the symbol version found |
| `cargo metadata` fails in a test job | `test` fails with Cargo's error |
| Smoke test or `test-command` fails | `test` fails; `publish` does not run |
| Uploading fails part way | `publish` fails; rerunning the job replaces the files (`--clobber`) and publishes the draft if the workflow made it |
| `gh` cannot tell whether the release exists | `publish` fails before it changes anything; it does not create a second release |

## Testing

- Unit tests in `cargo-emacs`: platform from triple (all table entries,
  zigbuild suffixes such as `.2.28` and `.2.17`, unknown triple), validation
  of `--platform`, splitting of `--platform`, `--zigbuild` and `--dir` from
  the passed options, adding `--release` (absent, `--release` present,
  `--profile x`, `--profile=x`), reading `--target` in both forms, parsing
  `rustc -vV` output.
- Integration tests in `cargo-emacs/tests/` with the existing fixture crate:
  `package` writes `<dir>/<name>-module-<host platform>.<ext>` and prints its
  path; the build is a release build (the file comes from
  `target/release`); `--platform` overrides the name; an unknown `--target`
  without `--platform` fails with exit status 1 before Cargo runs.
- `tests/module-release.sh` runs the scripts of `prepare` and `publish`,
  taken from the YAML, with real `cargo metadata` and `jq` and a fake `gh`.
  CI runs it on Linux.
- The dry run in emrs builds and tests `echo` and `grep` on all four
  platforms, with the smoke test and a call through `EMRS_EL_DIR`. Its passing run
  on the pull request is the test of the workflow.
- Manual: the `publish` path runs only on a tag. It is checked once by
  calling the workflow from a scratch repository owned by the user, tagged
  with that module's version. Whoever checks it confirms that the release
  has four assets (or one per requested platform) and a `SHA256SUMS` that `sha256sum -c` accepts after
  downloading.
- Not tested: zigbuild locally (it runs only in the workflow), Emacs 31 on
  Windows, other Windows Emacs builds.

## Tasks

- [x] 1. Add `package` to `cargo-emacs` as designed, with `--help` text and
  the unit and integration tests above. *Done when*
  `cargo fmt --all -- --check`,
  `cargo clippy --workspace --all-targets -- -D warnings` and
  `cargo test --workspace` pass, and
  `cargo run -q -p cargo-emacs -- package -p echo-rs` prints the path of an
  existing `target/emacs/dist/echo-rs-module-<host platform>.<ext>`.
- [x] 2. Write `.github/workflows/module-release.yml` and
  `.github/workflows/release-check.yml` as designed. *Done when* the release
  check passes on the pull request for all four platforms, including the
  glibc check on both Linux platforms, the smoke test and the echo round
  trip through `EMRS_EL_DIR` with both Emacs versions, and a deliberate failure is seen to fail the run once (for
  example a temporary smoke test with a wrong version, removed afterwards).
- [x] 3. Check the `publish` path manually as described under Testing, with
  the user's permission and a repository they name. *Done when* the release
  holds one asset per requested platform and `SHA256SUMS`, and `sha256sum -c SHA256SUMS` passes on
  the downloaded files.
- [x] 4. Documentation: README section "Releasing prebuilt modules" (the
  contract, `cargo emacs package`, the caller workflow, the version bump after
  a release from ADR 0004, `sha256sum` for manual releases), `cargo-emacs`
  and workflow rows in `docs/architecture.md`, the backlog items
  "Prebuilt artifacts and distribution" (now "Installer for prebuilt
  modules") and "`cargo emacs`: further
  subcommands" reduced to what remains, and `docs/next-steps.md` naming the
  installer spec as next. *Done when* the README commands match the tool's
  `--help` and the workflow's inputs, and the doc-checker reports nothing
  stale.

## Changes during implementation

The text above describes the result. It differs from the approved draft in
these points:

- macOS x86_64 was dropped after the first CI run could not install Emacs
  on the Intel runner (ADR 0007); five platforms became four.
- From the review: `-r` counts as a profile choice; `package` fails when the
  library was built for another platform than the derived one; the
  workflow's jobs other than `publish` have a read-only token; third-party
  actions are pinned to commits; a release the workflow creates is a draft
  until its files are uploaded, and a prerelease for versions with `-`;
  `platforms` is validated; the release check also runs on changes to
  `elisp/` and the workspace manifests.
- Task 3 published emrs-dirdiff v0.1.0 with the publish job from before the
  review; the draft flow was checked with `gh` by hand, apart from
  `gh release edit --draft=false` (backlog).
