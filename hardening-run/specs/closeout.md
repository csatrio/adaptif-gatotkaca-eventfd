# closeout: verify the whole branch, bring the documents in line, report

**Status**: specified, not done. **Depends on**: p1 to p7 passed by their judges. **Owns**:
`hardening-run/REPORT.md` (new), `CHANGELOG.md`, and corrections to documentation that the phases left
inconsistent. It changes code only to repair what its own checks find, in one commit per repair.
**Out of scope**: a version bump, a tag, a push, a merge into `master`, a release (D3).

## Steps, in order

1. **State**: `git log --oneline fadda0b..HEAD`, `git status --porcelain` (must be empty), and every
   `<phase>_judge.md` baton in the relay's state folder. List the phases, their commits and their "decided
   unattended" entries.
2. **The gate**, all of it (an incremental build is fine):
   - `cargo fmt --check`
   - `cargo clippy --all-targets --features mio,ffi -- -D warnings`
   - `cargo test --features mio --no-fail-fast`
   - `cargo test --features force-shim,mio --no-fail-fast`
   - `cargo test --features ffi --lib`
   - `cargo +nightly miri test --lib channel::lane`
   - `cargo +nightly miri test --lib -- pool::tests::buddy pool::tests::lease`
   - minimum supported Rust: `cargo +1.85 check --features mio,ffi` (passed at the base commit)
3. **C examples** (AGENTS.md section 8): `cargo rustc --release --features ffi --crate-type staticlib`, then for
   each `examples/c/*.c`: `cc -std=c11 -Wall -Wextra -Werror -Iinclude <file>
   target/release/libadaptif_gatotkaca_eventfd.a -lpthread -lm -o <temporary file>` and run it; every one exits 0.
   Remove the binaries.
4. **Other targets** (D7): for each of `x86_64-pc-windows-msvc`, `x86_64-unknown-freebsd`, `x86_64-unknown-netbsd`,
   `x86_64-unknown-illumos`, `aarch64-apple-darwin`: `rustup target add <triple>`, then `cargo clippy --target
   <triple> --all-targets --features mio,ffi -- -D warnings`. A target that cannot be added (no network) or cannot
   be checked without a foreign C toolchain is recorded as "not checked: <the error's first line>", not worked
   around. A clippy error in code a phase changed is repaired here and noted.
5. **Whole-branch review** of `git diff fadda0b..HEAD -- . ':!hardening-run'` with the review lenses listed for this
   node: correctness against each `specs/p*.md`, failures that disappear, tests that would not catch a revert,
   `// SAFETY:` comments and `# Safety` sections (the project's lints demand them), comments that no longer match
   the code. Repair what is found; a finding that needs a design decision goes into the report under "for the
   user" and is left alone.
6. **Documents**:
   - `CHANGELOG.md`: one `## [Unreleased]` section with `### Fixed` and `### Changed`, an entry for every phase in
     the words of a user of the crate, no duplicates, no entry for something that was reverted.
   - `AGENTS.md`, `README.md`, `include/adaptif_gatotkaca_eventfd.h`, the crate and module docs: every statement
     the phases made false is corrected (search for: `recv_bulk_vec`, `peer_gone`, `spawn`, `bind`, `count < 8`,
     `pass straight through`). `cargo doc --no-deps --features mio,ffi` builds without warnings.
   - `hardening-run/TASKS.md`: mark what the relay did; `hardening-run/PLAN.md`: add a line under each phase's row
     only if the phase ended differently from its specification.
7. **Benchmark**, final: `cargo build --release --example channel_bench`, 3 runs; the medians next to the
   planning session's reference (FINDINGS, "Baseline") in the report.
8. **`hardening-run/REPORT.md`**: per phase: the finding, the commits, the tests added and which of them were seen
   failing before the change, what the judge sent back and why; every "decided unattended" with its reason; the
   benchmark table; what was not verified (Windows, macOS, the BSDs, Android, anything skipped in steps 3 and 4);
   the "Not scheduled" table of `FINDINGS.md` restated as the open list for the user; the exact commands to
   release if the user wants to (none is run).
9. **Leftovers**: measure `target/` per sub-folder before and after; remove `target/miri` and the build folders of
   targets added in step 4 only if the filesystem has less than 10 GiB free; never remove
   `target/relay-hardening` (the relay's state). Report the numbers.
10. Commit: `Hardening run: closeout (changelog, documents, report)`. The tree is clean afterwards.

## Verdict
`DONE` when steps 2 and 3 pass and the report exists. A failure in step 2 that a repair here does not fix in three
tries: `BLOCKED: <the command and its first failing line>`.
