# Hardening run: findings

Review of `adaptif-gatotkaca-eventfd` at `fadda0b` (0.3.3), branch `hardening`, 2026-12-04.
Machine: Linux 7.0.0-44 x86_64, 8 cores, rustc 1.100.0. Lenses: silent failures, root cause, lock-free and shared
state, unsafe, hot paths, simplification.

Verdict: the crate is carefully written and its invariants are mostly tested, but **its own gate is red on a current
Linux kernel**, and six defects were reproduced: two lose data, two hang or misreport a live peer, two are in the
listener's file handling. One hardening item (a double fetch) was found by reading only. One hot-path change
measured faster. Everything scheduled is in `PLAN.md`; what is not scheduled is at the end, for the user.

Words used: **verified** = reproduced here by a test or a program (the probe is quoted); **by construction** = the
steps were carried out one by one and each did what the claim says, but random stress did not hit the interleaving;
**inferred** = from reading, not run. Severity is by consequence in ordinary use: Critical, High, Medium, Nit. A
defect that needs an interleaving or input ordinary use rarely produces is ranked one level lower.

## What was covered

| Area | How |
|---|---|
| `src/sys/shm.rs`, `unix_shim.rs`, `native.rs`, `unix_share.rs`, `region/{mod,unix,zombie}.rs` | read whole |
| `src/channel/{mod,lane,bulk,mpsc,share}.rs`, `src/pool.rs`, `src/process.rs`, `src/lib.rs`, `src/shared_memory.rs` | read whole |
| `src/compat.rs` | public part, native part and shim registry read; its tests skimmed |
| `src/ffi.rs` (2833 lines) | structure, panic guard and pointer handling skimmed; not read line by line |
| `src/sys/windows.rs`, `src/sys/region/windows.rs` | module docs and the `Signal` part read; **not reviewed in depth, nothing run** |
| `tests/` | `differential.rs` read; the others used as conventions |

Baseline of the gate (AGENTS.md section 8) before any change:

| Command | Result |
|---|---|
| `cargo fmt --check` | pass |
| `cargo clippy --all-targets --features mio,ffi -- -D warnings` | pass |
| `cargo test --features mio --no-fail-fast` | **1 failed**: `compat::tests::buffer_io` (F1); all other suites pass |
| `cargo test --features force-shim,mio` | **3 failed** in `tests/differential.rs` (F1) |
| `cargo test --features ffi --lib` | **1 failed**: `compat::tests::buffer_io` (F1) |
| `cargo +nightly miri test --lib channel::lane` | pass (14 tests, 81 s) |
| `cargo run --release --example channel_bench` | 15 s; 64-byte messages 15.5 M/s, `recv_batch` 14.0 M/s, ping-pong 0.30 us |
| cross-target clippy | not run: only the host target is installed |

## Scheduled

### F1. The gate is red on Linux 6.9 and later: `write(2)` on an eventfd now demands exactly 8 bytes (High, verified)
- Where: `src/compat.rs` `imp::eventfd_write_buf` (native, passes `count` to `libc::write`);
  `src/compat.rs` test `buffer_io`; `tests/differential.rs` `kernel_write`.
- What: the kernel used to accept any `count >= 8`; since 6.9 it returns `EINVAL` unless `count == 8`. The crate's
  contract, in the Rust docs, the C header (`EINVAL if count < 8`) and AGENTS.md section 3, is "at least 8 bytes,
  the first 8 are used". The shim keeps that contract; the native C path does not any more.
- Case: `gk_eventfd_write_buf(fd, buf, 16)` returns 8 on macOS, Windows and Linux before 6.9, and -1 `EINVAL` on
  this machine.
- Evidence: `compat.rs:1198` `left: -1 right: 8`; differential: `step #0 Io(0, WriteBuf(0, 9)): shim Ok(0), kernel
  Err(22)`.
- Change: phase p1. The native path writes exactly 8 bytes when `count >= 8`; the differential oracle does the
  same; documentation says raw `write` on a native descriptor follows the running kernel.

### F2. A receiver can report `BrokenPipe` while the sender's last message is queued (High, by construction)
- Where: `src/channel/mod.rs` `End::wait`, the `peer_closed()` test after `ready()`.
- What: `wait` checks `ready()`, then `peer_closed()`. A sender that publishes its last message and is dropped
  between the two makes `wait` return `BrokenPipe` with a message in the ring. The contract is "dropping the sender
  lets the receiver drain what is left". The blocking loop a few lines below has the right order (`peer_gone()`,
  then `ready()` again); this branch does not.
- Case: producer thread sends the final result and exits; the consumer, entering its wait at that instant, sees
  `BrokenPipe` and stops, and the result is lost.
- Evidence: a unit test whose `ready` closure performs the send and the drop: `wait returned Err(BrokenPipe);
  queued message: Ok(Some(4))`. A stress of 320 000 send-then-drop pairs did not hit it, hence High and not
  Critical.
- Change: phase p2.

### F3. `recv_bulk_vec` in non-blocking mode discards the transfer it was reading (High, verified)
- Where: `src/channel/bulk.rs` `GkReceiver::recv_bulk_vec_kind`.
- What: when the rest of a transfer is not in the ring yet, `bulk_chunk` returns `WouldBlock`, the function calls
  `bulk_end()` (which marks the transfer "skipping") and returns `WouldBlock`. The next call throws the rest of that
  transfer away and waits for the following one. Any transfer larger than what is queued at the moment of the call
  is lost without an error; `out` keeps the partial bytes.
- Evidence: probe: `first call: WouldBlock, out.len() = 1000`; after the sender finished the 3000-byte transfer:
  `second call: Err(WouldBlock), out.len() = 1000`.
- Change: phase p3. Once a transfer has started, the rest is read in blocking mode (the mirror of `send_bulk`,
  which already blocks in non-blocking mode).

### F4. The sender's abort of a transfer the reader already abandoned is reported for the next transfer (Medium, verified)
- Where: `src/channel/bulk.rs` `GkReceiver::bulk_begin`, the discard loop.
- Case: reader drops a `BulkReader` early; the sender then drops its writer (ABORT record) and sends transfer B;
  `recv_bulk_vec` returns `ConnectionAborted` instead of B. A second call gets B.
- Evidence: probe: `asked for the next transfer (B, id 2): Err(ConnectionAborted)`.
- Change: phase p3.

### F5. A blocking channel call fails with `BrokenPipe` after 250 ms when the peer is in another PID namespace (High, verified)
- Where: `src/channel/mod.rs` `End::peer_gone`, `src/channel/mpsc.rs` `GkMpSender::peer_gone`; the pids in
  `lane::Meta`.
- What: each end records its owner's pid as that process sees it. The other end passes it to `process_alive`, in its
  own PID namespace, where it names nothing or another process. Containers that share a channel over a unix socket
  are the ordinary case.
- Evidence: `unshare -Urpf --mount-proc` child: `sender pid recorded Some(3348437); blocking recv returned
  Err(BrokenPipe) after 250.3 ms`; the sender was alive and sent 750 ms later.
- Change: phase p5. Each end also records its PID namespace (Linux, Android); when the two differ, liveness is
  "cannot tell", which the crate already defines as alive.

### F6. `GkProcess::spawn`: every call on the connection blocks for ever when the child exits before connecting (High, verified)
- Where: `src/process.rs` unix `imp::Process::stream` (`listener.accept()` with no way out).
- Evidence: probe with `true` as the child: `send to a child that exited without connecting: Err(Timeout)` after 3 s.
- Change: phase p4 (unix). Windows has the same wait in `ConnectNamedPipe`; see N3.

### F7. Two listeners can own one name (Medium, by construction)
- Where: `src/process.rs` unix `imp::lock` and `Drop for Listener`.
- What: `Drop` unlinks the lock file while holding the lock. A binder that had opened the old file gets the lock on
  an unlinked inode; the next binder creates a new file and gets "the" lock too, removes the first one's socket and
  binds its own. The first listener then waits in `accept` for ever.
- Evidence: step by step: `T2 flock on the old lock file: 0; file still linked: false`, then `T3 bind while T2 holds
  its lock: Ok(())`. A stress of 8 threads did not hit the window.
- Change: phase p4.

### F8. `GkListener::bind` deletes whatever file is at the path (Medium, verified)
- Where: `src/process.rs` unix `Listener::bind` (`remove_file(&path)` before `UnixListener::bind`).
- Case: `GkListener::bind("/srv/app/config.toml")` (a name with `/` is a path) deletes the file.
- Evidence: probe: `bind: Ok(()); file now: FileType { is_file: false, .. }`.
- Change: phase p4: only a socket is removed; anything else is `AlreadyExists`.

### F9. A received channel or pool header is validated, then read again (Medium, inferred)
- Where: `src/channel/lane.rs` `Layout::accepts` then `Layout::new` (via `Ring::with_region`); `src/pool.rs`
  `Mapping::accepts` then `Mapping::new`.
- What: the sizes are checked against the mapped length, then loaded a second time from the shared header to build
  the lanes or the view. A peer that changes them between the two loads gets a ring capacity or a block count
  beyond the mapping: out-of-bounds reads and writes in the receiving process. The crate's stated position is that
  shared memory is validated (sealed sizes, bounds-checked records); this is the one place where the checked value
  and the used value are different loads.
- Not exploited here; the window is a few instructions. Ranked by what it costs when it happens.
- Change: phase p6: validate once, build from the validated copy.

### F10. `End::wake_peer` writes the peer's cache line on every message (performance, measured)
- Where: `src/channel/mod.rs` `End::wake_peer` (`waiting.swap(0)` unconditionally). `GkMpSender::wake` already
  loads first and swaps only when the flag is set.
- Measured (9 runs of 3 M messages each, medians, two builds of the same probe, before -> after): 64-byte
  `recv` 14.5 -> 15.1 M/s; 16-byte 16.4..18.1 -> 18.2..18.3 M/s; `recv_batch` 64-byte 12.9 -> 13.9 M/s; 1 KiB
  unchanged (copy-bound). Small, consistent, and three lines.
- Change: phase p7.

## Not scheduled: for the user

| # | What | Why not now |
|---|---|---|
| N1 | Cache the opposite index (sender caches head, receiver caches tail) on the single-producer lane | Measured: 16-byte +14 % in one run and 0 % in the next, 64-byte 0..6 %. It adds an invariant (`head <= cached tail`) at four call sites; the prototype broke `recv_batch` ("corrupted channel ring"). Not worth the risk for a gain inside the noise. |
| N2 | `BulkWriter` dropped unfinished blocks in `drop` until the ring has room, also in non-blocking mode | Documented behaviour ("waits for ring space if needed"). A deferred abort record would fix it; it changes the transfer state machine. An event loop can avoid it by calling `finish()` or pausing. |
| N3 | Windows: the `spawn` wait (`ConnectNamedPipe`) has the same hang as F6; the Windows shim was not reviewed in depth | Nothing Windows can be run here. p4 leaves the Windows path as it is and says so. |
| N4 | unix `spawn`: the private socket relies on the umask; `expect_pid` is a no-op, so any process of a user the mode lets in can connect first and receive what was meant for the child | Tightening (mode `0600`, same-user check, or checking the peer's pid as Windows does) changes behaviour for children started through a wrapper or as another user. A decision for the user. |
| N5 | An end in transit (`GkProcess::send(&end)`) has no owner; if the recipient dies before `recv_as`, the other end never learns (`peer_gone() == false`, verified) | Recording the recipient needs two more header words: `Meta` would grow past 64 bytes, which moves the rings and breaks sharing with 0.3.3 processes (layout 5). Belongs to the next layout revision. p5 documents the limit. |
| N6 | The shim lock holds a pid: a reused pid keeps waiters waiting (documented); a waiter asks the OS about the holder every sleep step (up to 5 system calls per millisecond on Linux `force-shim`) | Shim platforms only; no report of a problem. |
| N7 | `wake_peer`, `close` and `wait` ignore a failed doorbell write (`let _ =`) | The doorbell is a non-blocking eventfd whose counter cannot overflow in practice; blocking waits re-check every 250 ms. A non-blocking poller would stall if the write ever failed. No way to provoke it was found. |
| N8 | `mem::forget` of an `MpSendSlot` stalls the multi-producer lane for good | Needs deliberate misuse; documented ("don't hold a slot long"). |
| N9 | A non-blocking `UnixStream` given to `GkProcess::from` can lose part of a frame on `WouldBlock` | The docs say the connection is the crate's; an explicit `set_nonblocking(false)` in `From` would close it. Nit. |
| N10 | `anon_shm` (macOS, BSD) ignores a failed `shm_unlink`: the name would stay in the system | Cannot be run here. Nit. |
