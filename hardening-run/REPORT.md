# Hardening run: report

Branch `hardening`, base `fadda0b` (0.3.3), relay of 2026-12-04 (unattended; nobody was asked anything). Written by
the closeout node from the phases' batons (`target/relay-hardening/<node>.md`) and its own checks. Nothing was
pushed, merged, tagged, bumped or published (D3).

Verdict: every scheduled finding but one is fixed and tested. F10, the performance change, was measured and not
adopted. The gate is green, and so are miri, the minimum Rust version, the C examples and the clippy type-check of
all five other targets. No phase's work was sent back. Three judges added a small corrections commit. The judges
made seven unattended decisions. A few residual points are listed at the end for the user.

## 1. The branch

`git log --oneline fadda0b..HEAD` before the closeout commit (12 commits):

| Commit | Phase | What |
|---|---|---|
| `4cd3d18` | planning | findings, plan, phase specifications and the relay |
| `b36abe2` | p1 | `eventfd_write_buf` writes 8 bytes of a longer buffer (Linux 6.9+ `EINVAL`) |
| `2e53425` | p1 | review corrections (a doc paragraph moved to where the spec puts it) |
| `1f7467b` | p2 | a receiver drains what the sender published before it closed |
| `6577e81` | p3 | `recv_bulk_vec` waits for the rest of a started transfer; an abandoned transfer's ABORT no longer fails the next |
| `945ad2e` | p4 | unix `spawn` fails with `BrokenPipe` when the child exits without connecting; `bind` checks its lock and removes only a stale socket |
| `0b57b39` | p4 | review corrections (`#[cfg(unix)]` on a test helper: Windows clippy failed; a test comment) |
| `0c7e305` | p5 | channel ends record their PID namespace |
| `cd7ae8e` | p5 | review corrections (a flaky p4 unit test, see p5) |
| `f88a992` | p6 | a received channel end or pool view is built from the validated header values |
| `2c10922` | p6 | review corrections (a test helper's doc comment) |
| `55bfe14` | p7 | measured, not adopted; test `sleeping_ends_are_always_woken` added |

Every node finished on its first try (`<node>.n` = 1). Relay cost of the 14 phase sessions: 23.62 USD
(`events.jsonl`, `session_end.cost`). The closeout's own session is not counted.

## 2. Per phase

"Seen failing" means the test was run against the code without the fix and failed. Where the worker and the judge
both say so, both ran it.

### p1: the eventfd write count (F1, High)
- Finding: Linux 6.9+ rejects an eventfd `write(2)` of more than 8 bytes. The native `eventfd_write_buf` passed the
  caller's count through, so `gk_eventfd_write_buf(fd, buf, 16)` failed with `EINVAL`. That made the gate red on
  this kernel (4 failing tests).
- Change: the native path writes `count.min(8)`, and the differential test's kernel reference does the same (D5).
  The docs were updated in `src/compat.rs`, AGENTS.md sections 5 and 7, and the CHANGELOG.
- Tests: no new tests. The existing `compat::tests::buffer_io` (native and ffi) and three tests of
  `tests/differential.rs` (force-shim) were **seen failing** before the change (`-1` vs `8`; `Ok(0)` vs
  `Err(22)`), by the worker and the judge. The judge also saw `examples/c/smoke.c` fail without the fix.
- Judge: passed, with one correction (`2e53425`): the doc paragraph was placed after the first paragraph, where the
  spec puts it.
- Decided unattended (judge): the README's `GK_EVENTFD_WRAP_IO` paragraph was left unchanged. It is about the shim
  platforms, and its raw writes are exactly 8 bytes. The module doc's wording differs from the text the spec
  quoted, and the parenthetical was put inside the existing parenthesis as the smallest true edit.

### p2: the close race (F2, High)
- Finding: `End::wait` checked `ready()` and then the closed flag. A sender that published its last record and
  closed between the two made the receiver fail with `BrokenPipe`, and the record was lost.
- Change: after seeing the closed flag, `wait` looks at the lane once more (Acquire on the flag, Release in
  `close`).
- Tests (`src/channel/mod.rs`): `wait_delivers_what_the_peer_published_before_closing` and
  `wait_covers_the_bulk_lane` were **seen failing** (`BrokenPipe`) by the worker and the judge.
  `wait_reports_a_closed_peer_with_nothing_queued` and
  `a_sender_waiting_for_room_still_fails_when_the_receiver_closed` guard against over-correction and pass before
  and after.
- Judge: passed, no corrections.
- Decided unattended (judge): `GkMpSender::try_reserve_kind` does not re-test the closed flag after `arm()`
  returns `Ok`, so a non-blocking multi-producer send racing a close can return `Ok`. Accepted with no change. The
  same outcome was reachable before p2, and the fix belongs in `mpsc.rs`, which p2 does not own. See section 7.

### p3: bulk receive (F3, F4, High and Medium)
- Findings: (F3) `recv_bulk_vec` in non-blocking mode gave up on a transfer half-read and discarded the rest. (F4)
  A transfer the reader had abandoned and the sender then aborted was reported as `ConnectionAborted` on the next
  transfer.
- Change: once a transfer has started, `recv_bulk_vec` reads its remaining chunks in blocking mode (D6) and
  restores the mode on every path. The discard loop of `bulk_begin` now ends quietly on the abandoned transfer's
  ABORT, which also fixes `bulk_reader()` and the C `gk_receiver_bulk_begin`. Docs were updated in the doc
  comment, AGENTS.md 6a, the README and the CHANGELOG.
- Tests (`tests/channel.rs`): `nonblocking_recv_bulk_vec_waits_for_a_started_transfer` (`WouldBlock`) and
  `abort_of_an_abandoned_transfer_is_not_reported_for_the_next` (`ConnectionAborted`) were **seen failing** by the
  worker and the judge. `recv_bulk_vec_restores_the_mode_on_errors` guards the restore. It cannot fail before the
  change, but it caught the judge's mutation that dropped the restore. All three are bounded by 10 s.
- Judge: passed, no corrections.
- Decided unattended (judge): the one-clause README addition was kept, because the README's non-blocking bullet
  would otherwise be untrue for `recv_bulk_vec`.

### p4: the listener and spawn (F6, F7, F8, High and Medium)
- Findings: (F6) unix `GkProcess::spawn` blocked forever when the child exited without connecting. (F7) Two
  listeners could own one name after a race with a dropped listener's lock file. (F8) `GkListener::bind` deleted
  whatever file was at the path.
- Change: a pending spawn polls every 100 ms and gives up with `BrokenPipe` (C: `EPIPE`) once
  `process_alive(child)` is false, after one last look at the accept queue. The lock now counts only on the file
  the path names (dev/ino check, 16 rounds). `bind` removes only a stale socket; anything else is
  `AlreadyExists`. Docs were updated in the Rust docs, the C header, AGENTS.md section 6 and the CHANGELOG.
- Tests: `bind_refuses_a_path_that_is_not_a_socket` (the file was replaced) and
  `spawn_of_a_child_that_exits_without_connecting_fails` (5 s timeout) in `tests/process_share.rs` were **seen
  failing** by the worker and the judge. The unit tests `a_lock_on_an_unlinked_file_is_not_taken` and
  `accept_child_gives_up_when_the_child_has_exited` use new private functions, so they cannot compile before the
  change. The judge's L2 mutation made the lock test fail.
- Judge: passed, with corrections in `0b57b39`. The new test helper had no `cfg`, so Windows clippy failed on dead
  code (the judge added the Windows target, D7). A test comment was also fixed.
- Decided unattended (judge): the doc comment of the crate-private `GkProcess::expect_pid` was updated outside the
  owned files, because it said "no-op on unix".

### p5: PID namespaces (F5, High)
- Finding: a channel peer in another PID namespace (containers) was looked up by a pid that means another process
  here, so a blocking call failed with `BrokenPipe` after 250 ms.
- Change: each end records its PID namespace (the inode of `/proc/self/ns/pid` on Linux and Android, 0 elsewhere)
  in what was zero padding of `Meta`. The layout and its version are unchanged, and 0.3.3 peers stay compatible.
  Liveness is not inferred from a pid recorded in a different, known namespace. Docs were updated (Rust, AGENTS.md
  6 and 6a, README, C header) and so was the CHANGELOG.
- Tests: `tests/pidns.rs::channel_survives_a_pid_namespace_boundary` (child in `unshare -Urpf --mount-proc`) was
  **seen failing** (child `BrokenPipe`) by the worker and the judge, and it ran here rather than being skipped.
  `a_peer_in_another_pid_namespace_is_not_reported_dead` was **seen failing** at its middle assertion by the
  worker. `liveness_applies_only_within_one_namespace`, `pid_namespace_is_stable` and
  `header_layout_is_the_0_3_3_layout` test new functions or the layout, and also run under miri.
- Judge: passed, with corrections in `cd7ae8e`.
- Decided unattended (judge): the p4 unit test `a_lock_on_an_unlinked_file_is_not_taken` failed 2 times in 40
  force-shim runs. A child forked by a parallel test kept the flock. The judge fixed it with an explicit `LOCK_UN`
  (test only; 0 failures in 80 runs afterwards). This is outside p5's files, but it was the smallest change that
  keeps the gate reliably green.

### p6: validate once (F9, Medium, hardening)
- Finding: a received channel header or pool header was validated and then read a second time to build the lanes
  or the view. A peer could change it in between.
- Change: `Layout::accepts -> Option<(Sizes, u32)>`, `Layout::new(base, sizes, mode)`,
  `Mapping::accepts -> Option<Geometry>` and `Mapping::new(region, geometry)`. All four receive paths (unix and
  Windows, channel and pool) build from the accepted values. CHANGELOG `### Changed`. There is no public API
  change.
- Tests: `a_layout_keeps_the_sizes_it_was_accepted_with` and `a_view_keeps_the_geometry_it_was_accepted_with` are
  structural; the spec marks no "fails before". The worker saw old-signature equivalents fail on `cd7ae8e`. The
  judge reintroduced the second load in the new constructors as a mutation, and both tests failed.
- Judge: passed, with corrections in `2c10922` (a test helper's doc comment).
- Decided unattended (judge): `Mapping::accepts` loads `magic` (Acquire) before the geometry words. The results
  are unchanged, and the order now pairs with the Release store.

### p7: wake fast path (F10, performance): measured, not adopted
- Finding: `End::wake_peer` swaps the peer's waiting flag on every message. Loading it first should save a cache
  line transfer.
- Outcome: the worker made the change as specified and measured it twice (5 runs each, the second set
  alternated). The 64-byte row was **4.5 % lower both times** and `recv_batch` 64 was 8 % higher. Following spec
  5.3, the change was reverted and only the test was kept. The judge's own third measurement showed every row
  within noise (64 B −1.4 %). `src/channel/mod.rs` is identical to `2c10922`, so F10 stays open as an idea.
- Test: `tests/channel.rs::sleeping_ends_are_always_woken` (20 000 round trips; the longest must be under 200 ms;
  60 s watchdog). With no fix to undo, it was checked by mutation. The worker removed the doorbell write and the
  judge swapped the wrong flag; both runs failed at the 60 s watchdog.
- Judge: passed as "measured, not adopted", no corrections.
- Decided unattended (judge): the phase passes although the judge's own measurement did not repeat the −4.5 %, since
  no measurement supported adopting the change. No CHANGELOG entry, because the change was reverted. The spec's
  part 6 `rg` check describes the adopted outcome and does not apply.

## 3. The closeout's checks (closeout session 1)

| Step | Command | Result |
|---|---|---|
| 2 | `hardening-run/run.sh gate closeout`: `cargo fmt --check`; `cargo clippy --all-targets --features mio,ffi -- -D warnings`; `cargo test --features mio --no-fail-fast`; `cargo test --features force-shim,mio --no-fail-fast`; `cargo test --features ffi --lib`; `cargo +nightly miri test --lib channel::lane` | exit 0: 89 `test result: ok` lines (more from the re-run child processes; about 690 passes in all), 0 failed, 0 `--KO--`, 38 `--OK--`; 2 ignored, both the doctest `src/sys/mod.rs - sys (line 6)`, which was ignored at the base too; miri lane 16 passed (81.9 s) |
| 2 | `cargo +nightly miri test --lib -- pool::tests::buddy pool::tests::lease` | exit 0, 2 passed (53.8 s) |
| 2 | `cargo +1.85 check --features mio,ffi` | exit 0 (also after the closeout's doc edits) |
| 3 | `cargo rustc --release --features ffi --crate-type staticlib`, then `cc -std=c11 -Wall -Wextra -Werror -Iinclude <file> target/release/libadaptif_gatotkaca_eventfd.a -lpthread -lm` and a run of each | all 6 (`channel`, `mpsc_pool`, `process`, `shared_memory`, `smoke`, `wrap_io`) compile and exit 0 ("all checks passed"); binaries removed |
| 4 | `cargo clippy --target <t> --all-targets --features mio,ffi -- -D warnings` | exit 0 for `x86_64-pc-windows-msvc`, `x86_64-unknown-freebsd`, `x86_64-unknown-netbsd`, `x86_64-unknown-illumos`, `aarch64-apple-darwin` (type-check only) |
| 6 | `RUSTDOCFLAGS="-D warnings" cargo doc --no-deps --features mio,ffi` | exit 0, no warnings |

Notes on step 4: the Windows target had already been added by the p4 judge. The other four were added here. The
illumos download hit the closeout's 300 s timeout once and succeeded on a second try with a longer timeout. No
clippy error was found, so nothing was repaired.

## 4. Whole-branch review (step 5)

Lenses applied to `git diff fadda0b..HEAD -- . ':!hardening-run'` (21 files, +1163 −115): correctness against
each `specs/p*.md`, silent failures, test strength (would the tests catch a revert), `unsafe` and `// SAFETY:`
comments, comments against code, public API, portability.

- Correctness: every phase's code matches its specification as its judge recorded. No new defect was found.
- Tests: every fix has a test that fails without it (section 2), and every bounded test has its bound (10 s, 5 s,
  20/25 s, 60 s).
- `unsafe`: each new block has its own `// SAFETY:` comment, and `Layout::new` has a `# Safety` section. Clippy's
  `undocumented_unsafe_blocks` is clean on all six targets.
- Silent failures: the swallowed `ConnectionAborted` in the discard loop and `EINTR` in `readable` are deliberate
  and commented. `read_pid_namespace` falls back to 0, which is documented as the 0.3.3 behaviour.
- Repairs to code: none needed.
- Documentation that the phases made false or incomplete, corrected in the closeout commit:
  - `include/adaptif_gatotkaca_eventfd.h` (top) and `README.md` (C section): "the gk_ functions pass straight
    through to libc" now says that `gk_eventfd_write_buf` writes 8 bytes of a longer buffer (p1 judge, section
    5).
  - `gk_write` (`src/ffi.rs` and the header): on native platforms every descriptor, eventfds included, is forwarded
    to `write(2)`, so the kernel's rule applies. Before p1, `gk_write` and `gk_eventfd_write_buf` failed alike on
    6.9+; now only `gk_write` does (p1 judge, section 5).
  - `gk_listener_bind` (header): unix leaves a non-socket file alone and fails (p4). The errno is not named; see
    section 7.
  - `src/channel/mod.rs` module doc, "Blocking and non-blocking": the two calls that wait in either mode,
    `send_bulk` and now `recv_bulk_vec` (p3 judge, section 5).
  - `CHANGELOG.md`: the F4 entry names the calls it affects. The section has 8 `### Fixed` entries (p1 to p5) and
    1 `### Changed` entry (p6), with no duplicates and no p7 entry (reverted).
- Searched as the spec says (`recv_bulk_vec`, `peer_gone`, `spawn`, `bind`, `count < 8`, `pass straight through`)
  in AGENTS.md, README.md, the header and the crate docs. Everything else found was already true.

## 5. Benchmark (step 7)

`cargo build --release --example channel_bench`, 3 runs, all exit 0. Machine: AMD Ryzen 5 7520U, 8 CPUs, governor
`performance`, load average 0.4 to 1.4. The reference is FINDINGS "Baseline" (planning session, base `fadda0b`). For
rows FINDINGS does not give, the p7 worker's "before" medians are shown (`2c10922`, whose hot path is the final
one). Messages per second unless stated.

| Row | Run 1 | Run 2 | Run 3 | Median | FINDINGS baseline | p7 "before" medians (2 sets) |
|---|---|---|---|---|---|---|
| 64-byte messages | 15238446 | 13193068 | 15807899 | **15.24 M** | 15.5 M | 15.24 M, 15.00 M |
| 1024-byte messages | 6677045 | 6725348 | 6668144 | 6.68 M | — | 6.72 M, 6.65 M |
| 65536-byte messages | 124050 | 124913 | 125354 | 124913 | — | — |
| bulk 1 GiB, GiB/s | 10.79 | 10.00 | 10.69 | 10.69 | — | — |
| latency during a transfer, median / p99 µs | 2.4 / 3.4 | 2.4 / 15.9 | 2.4 / 14.7 | 2.4 / 14.7 | — | — |
| `recv_batch` 64 | 13386415 | 13658825 | 13657615 | **13.66 M** | 14.0 M | 13.40 M, 13.63 M |
| `recv_batch` 1024 | 7310243 | 7448038 | 7480255 | 7.45 M | — | 7.37 M, 7.33 M |
| MPSC 1 / 2 / 4 / 8 producers | 11.73 / 14.30 / 22.93 / 15.73 M | 11.75 / 14.23 / 24.30 / 16.49 M | 11.90 / 14.47 / 23.80 / 16.98 M | 11.75 / 14.30 / 23.80 / 16.49 M | — | — |
| pool hand-overs 4 KiB / 64 KiB / 1 MiB | 1.72 / 2.50 / 4.14 M | 1.78 / 2.55 / 4.20 M | 1.81 / 2.59 / 4.10 M | 1.78 / 2.55 / 4.14 M | — | — |
| ping-pong round trip, µs (lower is better) | 0.29 | 0.29 | 0.33 | **0.29** | 0.30 | 0.30, 0.29 |

Reading: the final code is where the base was. The 64-byte and `recv_batch` 64 medians are 1.7 % and 2.4 % under
the planning session's figures, but inside the spread of the same rows on this machine at `2c10922`. No phase
changed the per-message path: p2 adds a second `ready()` only after the closed flag was seen, and p5 adds a load
only on the liveness path.

## 6. What was not verified

- **Windows**: clippy type-check only (the p4 to p7 judges and the closeout). No test ran; there is no Windows
  machine. The p6 call sites in `share.rs` and `pool.rs` (`take`) compile and were never run. The `spawn` hang
  (F6) remains on Windows by design (N3), and the Windows shim was not reviewed in depth.
- **macOS (aarch64-apple-darwin), FreeBSD, NetBSD, illumos**: clippy type-check only. Nothing was linked or run.
  The behaviour of `poll`, `flock`, `waitid` and the dev/ino lock check (p4) on those systems was reasoned, not
  tested.
- **iOS, Android, OpenBSD, DragonFly, 32-bit targets**: not even type-checked (not in the closeout's target list).
  `read_pid_namespace` on Android shares the Linux code; it was not run there.
- **Linux kernels before 6.9**: not run. That p1's `count.min(8)` gives the documented result there is argued from
  the old kernel behaviour (any count of at least 8 accepted).
- **Races (p2, p5, p7)**: no model checker (loom). The deterministic injection tests of p2 and the lost-wake-up test
  of p7 stand in. The torn (pid, namespace) read of p5 (section 7) is untested.
- **p4 A3** (a connection arriving during the last 100 ms poll, just before the child exits): no test can hit the
  window. Reasoned only.
- **Docker run of AGENTS.md section 8**: not run; the host is Linux 7.0, and the native and forced-shim runs ran
  here directly.
- `pool::tests::a_view_keeps_the_geometry_it_was_accepted_with` needs a real memfd, so it does not run under miri.

## 7. For the user

### Decided unattended by the closeout
- **C errno of the new `bind` refusal is `EIO`.** `error::to_errno` has no arm for `ErrorKind::AlreadyExists`. Not
  changed. Mapping it to `EEXIST` would also change the errno Windows reports for any `ERROR_ALREADY_EXISTS` (D9),
  and it is a choice of C API. The header now says the call fails without naming the errno. Remedy if wanted:
  `EEXIST` in `error::errno` (unix `libc::EEXIST`, Windows CRT 17), an `AlreadyExists => EEXIST` arm, and one
  clause in the header.
- **Doc-only corrections** (section 4) went into the closeout commit, not into separate repair commits: no code was
  repaired.
- **PLAN.md outcome lines** were added as table rows (`↳ p5 outcome`, `↳ p7 outcome`) right under the phases'
  rows, so the table stays valid. The other phases ended as specified.
- **Leftovers**: kept per the spec's rule (35 GiB free, more than 10 GiB); see section 8.

### Points the judges raised and left (none is a regression against 0.3.3)
1. **p5: a torn (pid, namespace) read** (p5 judge, section 6). A reader in namespace X loads the peer's pid
   (owner B in Y). B then hands the end to C in X, and the reader loads ns = X and looks up B's pid in X. The
   result can be one false "dead", i.e. a `BrokenPipe` from a blocking call. The window is a preemption lasting
   a whole hand-off, with three namespaces arranged this way. Layout-preserving fix: in both `peer_gone`s, load
   the pid again after the namespace and answer "not dead" if it changed. For `claim` after `fork` into a new
   namespace, `set_owner` would first swap the pid to 0.
2. **p2: `GkMpSender::try_reserve_kind`** does not re-test the closed flag after `arm()` returns `Ok(true)`. A
   non-blocking send racing the receiver's close may return `Ok` for a message nobody reads. This was possible
   before p2 too. Optional fix: `self.check()?` after `arm()` succeeds.
3. **p3: readiness after the forced-blocking wait** (p3 judge, section 5). In a rare interleaving, `recv_bulk_vec`
   on a non-blocking receiver can return `Ok` with the doorbell cleared while a message is queued. An event loop
   that stops on a budget then does not wake for it. The same clear-then-`Ok` window exists in the non-blocking
   branch at the base. Cheap remedy: after R2, if the end was non-blocking and either lane has data, ring its own
   bell once.
4. **p3, cost of D6**: one thread that writes a transfer larger than the ring through a non-blocking writer and
   then calls `recv_bulk_vec` on the same channel now blocks forever (before, it lost the transfer). The doc points
   such users to `bulk_reader` + `pause`.
5. **p4, launchers**: a `spawn`ed command that exits before a descendant it started connects (a daemonising
   launcher) now gets `BrokenPipe` where it used to work. This is documented ("if the child exits"). One README
   line would make it explicit.
6. **p5, `peer_pid()` on channel ends** (`GkSender`, `GkReceiver`, `GkMpSender`) returns the pid as the peer
   recorded it in its own namespace. Its doc does not say so (not new). The README "Closing" bullet still says a
   dying peer is detected within a quarter second; the namespace limit is in the next bullet only. Also,
   `gk_mp_sender_peer_gone` has no comment in the C header (not new).
7. **F10 stays open**: the wake fast path showed no repeatable gain on this machine with the project's benchmark.

### The "Not scheduled" list of FINDINGS.md (left alone by the relay, D10)

| # | What | Why it was not scheduled |
|---|---|---|
| N1 | Cache the opposite index on the single-producer lane | Measured gain inside the noise; adds an invariant at four call sites; the prototype broke `recv_batch`. |
| N2 | A `BulkWriter` dropped unfinished blocks in `drop` until the ring has room, also in non-blocking mode | Documented behaviour; a deferred abort record would change the transfer state machine. Callers can `finish()` or `pause()`. |
| N3 | Windows: `spawn` waits in `ConnectNamedPipe` with the same hang as F6; the Windows shim was not reviewed in depth | Nothing Windows can run here; p4 left the Windows path and documents the wait. |
| N4 | unix `spawn`: the private socket relies on the umask; any process the mode lets in can connect first and receive what was meant for the child | Tightening (mode `0600`, same-user or peer-pid check) changes behaviour for children started through a wrapper or as another user. (`expect_pid` now records the pid on unix too, but only for the exit check, not to filter peers.) |
| N5 | An end in transit has no owner; if the recipient dies before `recv_as`, the other end never learns | Needs two more header words, which would break sharing with 0.3.3. Documented by p5. |
| N6 | The shim lock holds a pid: a reused pid keeps waiters waiting; waiters ask the OS about the holder every sleep step | Shim platforms only; no reported problem. |
| N7 | `wake_peer`, `close` and `wait` ignore a failed doorbell write (`let _ =`) | The doorbell cannot overflow in practice; blocking waits re-check every 250 ms. |
| N8 | `mem::forget` of an `MpSendSlot` stalls the multi-producer lane for good | Needs deliberate misuse; documented. |
| N9 | A non-blocking `UnixStream` given to `GkProcess::from` can lose part of a frame on `WouldBlock` | Docs say the connection is the crate's; `set_nonblocking(false)` in `From` would close it. Nit. |
| N10 | `anon_shm` (macOS, BSD) ignores a failed `shm_unlink` | Cannot be run here. Nit. |

## 8. Leftovers (step 9)

| `target/` sub-folder | Before the closeout | After |
|---|---|---|
| `debug` | 818 MiB | 819 MiB |
| `release` | 158 MiB | 158 MiB |
| `miri` | 78 MiB | 78 MiB (kept) |
| `x86_64-pc-windows-msvc` | 76 MiB | 76 MiB (kept) |
| `aarch64-apple-darwin` | — | 65 MiB (kept) |
| `x86_64-unknown-freebsd` | — | 64 MiB (kept) |
| `x86_64-unknown-netbsd` | — | 63 MiB (kept) |
| `x86_64-unknown-illumos` | — | 62 MiB (kept) |
| `doc` | — | 6.6 MiB (kept: `cargo doc` of step 6) |
| `relay-hardening` | 8.4 MiB | 9.4 MiB (the relay's state, never removed) |
| total | 1.2 GiB | 1.4 GiB |

- Free space on `/` (repository and `/tmp`): 36 GiB before, 35 GiB after. That is more than 10 GiB, so by the
  spec's rule `target/miri` and the per-target build folders were kept.
- The four `rust-std` components added to the stable toolchain (shared, in `~/.rustup`, kept) take 147 MiB
  (darwin), 158 MiB (FreeBSD), 145 MiB (NetBSD) and 142 MiB (illumos); Windows, added by the p4 judge, takes 119 MiB.
  To remove: `rustup target remove <triple>`.
- Removed: two stale listener socket and lock pairs in `/tmp` (`gkefd-p2e311c-*` from the planning probe and
  `gkefd-p34981f-*` from p4_build's "before" run). Their processes were gone and the locks free; each was 0 bytes.
  Also removed: the closeout's own logs in `/tmp/closeout1`.

## 9. To release, if you want to (nothing here was run)

The branch is 12 commits, plus the closeout's, ahead of `master`, which has not moved since `fadda0b`, so a
fast-forward is possible. `hardening-run/` is outside the package's `include` list and does not ship; whether it
belongs on `master` is your choice (`git rm -r hardening-run` before merging, or keep it as the record). A patch
version fits: everything is a fix or internal, and the header layout stays compatible with 0.3.3.

```sh
git switch master
git merge --ff-only hardening
# Cargo.toml: version = "0.3.4"
# CHANGELOG.md: "## [Unreleased]" -> "## [0.3.4] - <date>", a new empty "## [Unreleased]" above it, and the links:
#   [Unreleased]: https://github.com/csatrio/adaptif-gatotkaca-eventfd/compare/v0.3.4...HEAD
#   [0.3.4]: https://github.com/csatrio/adaptif-gatotkaca-eventfd/compare/v0.3.3...v0.3.4
cargo fmt --check
cargo clippy --all-targets --features mio,ffi -- -D warnings
cargo test --features mio
cargo test --features force-shim,mio
cargo test --features ffi --lib
cargo publish --dry-run
git commit -am "Release 0.3.4"
git tag v0.3.4
git push origin master v0.3.4
cargo publish
```
