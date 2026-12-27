# 0009 — The installer builds with plain cargo and takes the library from its messages

Date: 2026-10-19
Status: accepted; amended on 2026-12-26: the library path comes from cargo's
messages, no longer from `cargo metadata` and cargo's naming rules

## Context

When no release file fits, `emrs-install.el` builds the module in the
package's checkout (ADR 0006). quarry and emrs-dirdiff do this today with
`cargo build --release` and a library name written into their Elisp
(`libquarry.so`, `quarry.dll`), which repeats Cargo's naming rules.

`cargo emacs build` knows where the library is, but users of a package do
not have it installed, and installing it would mean another `cargo install`
and network access.

## Decision

The installer runs `cargo build --release --target-dir <checkout>/target
--message-format=json-render-diagnostics` (with `-p <package>` if the
package names one) and takes the library from the `compiler-artifact`
message of the package's cdylib target, as `cargo emacs` does (ADR 0002):
the file whose name ends in `module-file-suffix`. There must be exactly one.
`cargo metadata --no-deps --format-version 1` names the package before the
build. The installer does not use `cargo-emacs`.

Until 2026-12-26 the installer computed the path
`<target-dir>/release/<prefix><name><suffix>` instead. With a build target
from `CARGO_BUILD_TARGET` or `[build] target`, cargo writes to
`<target-dir>/<triple>/release/`, so the installer reported success with an
older library from `<target-dir>/release/`, or found none.

## Consequences

- Users need only Rust, as today.
- The installer repeats none of Cargo's naming rules. Cross builds and other
  profiles are out of its scope: a configured target of another system gives
  an error, and one of the same system but another architecture gives a
  module that does not load.
- An asynchronous build runs in a compilation buffer, so the messages go to
  a file through a shell redirection. The file lies in the install
  directory, not in a shared temporary directory, because its content
  decides which library Emacs loads. It is deleted when the build ends.
- The explicit `--target-dir` keeps the build products in the checkout,
  whatever `CARGO_TARGET_DIR` says.
