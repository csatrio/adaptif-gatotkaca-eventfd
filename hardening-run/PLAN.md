# Hardening run: plan

What the relay builds, in order. Findings and their evidence: `FINDINGS.md`. One specification per phase:
`specs/p1.md` to `specs/p7.md`, and `specs/closeout.md`. The answers the relay runs on: `decisions.md`.

Base: `fadda0b` (0.3.3) on branch `hardening`. Nothing here has been built: the specifications were written from
the code and from probes run in a scratch copy, and the probes were deleted.

## Phases

| Phase | Finding | Kind | Files it owns | Depends on |
|---|---|---|---|---|
| p1 write count | F1 | bug; makes the gate green | `src/compat.rs`, `tests/differential.rs`, docs | none |
| p2 close race | F2 | bug (data loss) | `src/channel/mod.rs` | p1 |
| p3 bulk receive | F3, F4 | bug (data loss) | `src/channel/bulk.rs`, `tests/channel.rs` | p1 |
| p4 listener and spawn | F6, F7, F8 | bug (hang), reliability | `src/process.rs`, `tests/process_share.rs` | p1 |
| p5 PID namespaces | F5 | bug (false `BrokenPipe`) | `src/sys/region/*`, `src/sys/mod.rs`, `src/channel/{lane,mod,mpsc,share}.rs`, `tests/pidns.rs` | p1, p4 |
| ↳ p5 outcome | as specified; its review commit `cd7ae8e` also fixed a flaky p4 unit test in `src/process.rs` (outside p5's files; decided unattended by the p5 judge) | | | |
| p6 validate once | F9 | hardening | `src/channel/{lane,mod,share}.rs`, `src/pool.rs` | p5 (same files) |
| p7 wake fast path | F10 | performance | `src/channel/mod.rs`, `tests/channel.rs` | p2, p6 (same file) |
| ↳ p7 outcome | **measured, not adopted** (spec 5.3): the 64-byte row was 4.5 % lower in two measurements, −1.4 % (noise) in the judge's; `End::wake_peer` keeps its swap, only the test `sleeping_ends_are_always_woken` was added (`55bfe14`); no CHANGELOG entry; F10 stays open | | | |
| closeout | all | verification, documents, report | `CHANGELOG.md`, `hardening-run/REPORT.md` | all |

Order and why:
1. **p1 first.** Every later phase is judged by the gate, and the gate fails today for a reason none of them
   touches. Until p1 is in, "the gate passes" cannot be told from "the gate fails as before".
2. **Bugs before hardening before performance**, and the phases that share a file run one after the other in the
   order of the table, so no phase rebases on another.
3. **p7 last of the code phases**: its benchmark must measure the final code.

Each phase is one `build` node (a worker that does what the specification says) and one `judge` node (which reads
the diff, runs the gate itself and sends the work back or passes it). There is no planning node: the plan is this
folder. A judge that finds a specification wrong corrects it in its baton, records the correction as "decided
unattended", and sends the work back to its build node.

## What every phase must leave behind

- The gate of AGENTS.md section 8 green (from p1 on): `cargo fmt --check`; clippy with `-D warnings` for
  `--all-targets --features mio,ffi`; `cargo test --features mio`; `cargo test --features force-shim,mio`;
  `cargo test --features ffi --lib`. The runner runs it too (`hardening-run/run.sh gate <node>`), and adds
  `cargo +nightly miri test --lib channel::lane` for p5, p6, p7 and the closeout.
- Each new test named in the specification, written first and seen to fail where the specification says it
  fails before the change.
- An entry under `## [Unreleased]` in `CHANGELOG.md` (Keep a Changelog: `### Fixed`, `### Changed`), in the words
  of a user of the crate.
- Documentation that still tells the truth: the doc comments of what changed, `AGENTS.md`, `README.md` and
  `include/adaptif_gatotkaca_eventfd.h` where they state the old behaviour.
- One commit per phase from the build node (message: `<phase title>: <what changed>`, no `Co-Authored-By`), plus
  one commit per round of corrections. No version bump, no tag, no push, no merge.

## Out of scope

- Windows behaviour: no Windows code path is changed on purpose. Where a shared signature changes (p5, p6) the
  Windows side is edited to match and is only type-checked, and only if the Windows target can be installed
  (closeout). FINDINGS N3.
- Everything in the "Not scheduled" table of `FINDINGS.md` (N1 to N10).
- A release: the version stays 0.3.3 and nothing is published.

## Cross-version compatibility

No phase changes the layout version of a shared object. p5 stores two words in what was zero padding of the
channel header: a 0.3.3 process ignores them, and a new process reads 0 ("unknown") from a 0.3.3 peer and behaves
as 0.3.3 did. Channels, pools, eventfds and shared memory stay shareable between 0.3.3 and the result.

## Risks

| Risk | What contains it |
|---|---|
| p5 and p6 touch the lock-free core's set-up code | They change what is stored and how lanes are built, not the record protocol; the miri lane tests are in the gate for those phases. |
| p7 changes the wake protocol | It is the form `GkMpSender::wake` already uses; the specification carries the ordering argument and a latency test that turns a lost wake-up into a failure. |
| p4's child-liveness loop could give up on a child that is only slow | It gives up only on `process_alive(pid) == false`, which answers false on evidence of exit only, and looks at the accept queue once more after that. |
| A specification is wrong about the code | The worker reports the point and goes on with what does not depend on it; the judge decides and records it. |
