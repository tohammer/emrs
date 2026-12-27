#!/bin/sh
# Build the test module, install it under the name Emacs expects, and run
# the ERT suite with module assertions enabled.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
# --dir: CARGO_TARGET_DIR would move the default install directory.
cargo run -q -p cargo-emacs -- build --dir "$root/target/emacs" -p emrs-test-module
# A test of emrs-rust-review-tests.el uses the grep example.
cargo run -q -p cargo-emacs -- build --dir "$root/target/emacs" -p grep-rs
set -- -l "$root/tests/elisp/emrs-tests.el" \
    -l "$root/tests/elisp/emrs-install-tests.el"
if [ -f "$root/tests/elisp/emrs-rust-review-tests.el" ]; then
    set -- "$@" -l "$root/tests/elisp/emrs-rust-review-tests.el"
fi
exec "${EMACS:-emacs}" --batch --module-assertions \
    -L "$root/elisp" -L "$root/target/emacs" \
    "$@" \
    -f ert-run-tests-batch-and-exit
