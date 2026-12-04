# Hardening run: tasks

Branch `hardening`, base `fadda0b` (0.3.3). Planning session of 2026-12-04, unattended, no subagents.
This file is the task list of the planning session and, below it, of the relay. The work the relay does is in
`PLAN.md` and `specs/`.

Status: `[ ]` open, `[~]` in progress, `[x]` done, `[-]` dropped (with the reason).

## A. Ground the review
- [x] A1. Read the skill pages named in the request (`rust/silent-failure-hunter.md`, `rust/code-simplifier.md`,
  `general/principal-architect.md`, `general/debugging/root-cause-debugger.md`), the general pages they add to,
  `combos/rust-library.md`, and the unattended-workflow template (`relay.sh`, `template/`, `unattended-runner.md`,
  `test_relay.sh`).
- [x] A2. Baseline of the gate: fmt and clippy pass; `compat::tests::buffer_io` fails (native, ffi); three tests of
  `tests/differential.rs` fail (`force-shim`). All four are finding F1. Everything else passes.
- [x] A3. What can run here: the host target only (no cross-target clippy), miri (nightly), docker, `cc`; MSRV
  toolchain 1.85 (`cargo +1.85 check --features mio,ffi` passes); user namespaces (`unshare -Urpf`) work.

## B. Review the code
- [x] B1. Eventfd core: `lib.rs`, `sys/native.rs`, `sys/shm.rs`, `sys/unix_shim.rs`, `counter.rs`.
- [x] B2. Sharing: `sys/unix_share.rs`, `process.rs`, `sys/region/{mod,unix,zombie}.rs`, `shared_memory.rs`.
- [x] B3. Channels: `channel/{mod,lane,bulk,mpsc,share}.rs`.
- [x] B4. Pool: `pool.rs`.
- [~] B5. C surface: `compat.rs` read (public part, native part, shim registry); `ffi.rs` only skimmed (structure,
  panic guard, pointer handling): not read line by line. Said so in `FINDINGS.md`.
- [-] B6. Windows shim: module docs and the `Signal` part read; not reviewed in depth, because nothing Windows can be
  run or type-checked on this machine. Listed as N3.
- [x] B7. Lenses: silent failures, lock-free and shared state, unsafe, hot paths, simplification (no simplification
  finding worth a change: the code is already plain).
- [x] B8. Reproduce: F1, F3, F4, F5, F6, F8 reproduced by probes; F2 and F7 shown by construction (stress did not
  hit them); F9 inferred; F10 and N1 measured. Probes ran in a scratch copy and were deleted.

## C. Design
- [x] C1. `FINDINGS.md`.
- [x] C2. `PLAN.md`.
- [x] C3. `specs/p1.md` .. `specs/p7.md`, `specs/closeout.md`.

## D. Relay
- [x] D1. `decisions.md`: twelve answers, all decided unattended, for the user to overrule before starting.
- [x] D2. `run.sh`, `prompt.md`, `relay.sh` (a copy of the academy's, identical). 15 nodes: a build node and a judge
  per phase, a closeout. Each node has its own skill pages as absolute paths.
- [x] D3. Tested: the academy's `test_relay.sh` passes on this machine; `shellcheck` clean; `./run.sh dry-run`
  renders 15 prompts; `./test_run.sh` (32 checks against a fake `claude` in throw-away clones: straight run, work
  sent back, rejected rounds, failing gate, wrong branch, the gate verb, detached start and wait) passes;
  `./run.sh gate` run once for real at the base commit (it fails at F1, as it must). No real session was started.

## E. Hand-over
- [x] E1. Commit `hardening-run/` on `hardening` (local only, no push).
- [x] E2. Report to the user.

## F. The relay's work (for the relay to mark; the closeout node updates this list)
- [x] p1 write count (F1): `b36abe2`, review `2e53425`.
- [x] p2 close race (F2): `1f7467b`.
- [x] p3 bulk receive (F3, F4): `6577e81`.
- [x] p4 listener and spawn (F6, F7, F8): `945ad2e`, review `0b57b39`.
- [x] p5 PID namespaces (F5): `0c7e305`, review `cd7ae8e` (also fixed a flaky p4 unit test).
- [x] p6 validate once (F9): `f88a992`, review `2c10922`.
- [-] p7 wake fast path (F10): measured, not adopted (64-byte row 4.5 % lower twice); only the test
  `sleeping_ends_are_always_woken` was kept (`55bfe14`). F10 stays open.
- [x] closeout: gate, miri, MSRV, C examples, other targets, documents, `REPORT.md` (see `REPORT.md`).

## Log
- 2026-12-04: session started. Tooling present: cargo 1.100 (MSRV toolchain 1.85 and nightly installed), just,
  shellcheck, shfmt, jq, flock, setsid, docker, cc, clang, claude 2.1.333. Only the host target is installed.
  No `ALIBABA_API_KEY`: the relay uses Claude models only.
- User, mid-session: "equip each worker with the appropriate skills, with absolute path". Done in `run.sh`
  (`--skills`, lists per phase).
- Candidate "cache the opposite index" measured and rejected (N1): the gain was inside the noise and the prototype
  broke `recv_batch`.
- Candidate "record the recipient of an end in transit" not scheduled (N5): it needs a larger channel header, which
  would stop 0.3.3 processes from sharing channels with the result.
- 2026-12-04, relay: p1 to p7 built and judged (one try each, no work sent back); closeout verified the branch and
  wrote `REPORT.md`.
