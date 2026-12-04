# AGENTS.md: using `adaptif-gatotkaca-eventfd` on every platform

Instructions for coding agents (and humans) writing code that uses this crate.
The crate name is `adaptif-gatotkaca-eventfd`; the Rust import is
`adaptif_gatotkaca_eventfd`; the main type is `GkEventFd`.

## 1. What you get on each platform

`GkEventFd` has Linux `eventfd(2)` semantics everywhere. What differs is the
object behind it, and that decides which OS calls are safe to use on it.

| Platform | Backend | Pollable object | Raw `read`/`write` on it |
|---|---|---|---|
| Linux, Android, FreeBSD 13+, NetBSD 10+, illumos | **native** kernel eventfd | the eventfd fd (`AsFd`, `AsRawFd`) | OK, it is a real eventfd |
| macOS, iOS, OpenBSD, DragonFly | **shim**: counter + pipe | pipe read end (`AsFd`, `AsRawFd`) | **Not OK**: use the crate API |
| Windows | **shim**: counter + loopback TCP socket pair | read socket (`AsSocket`, `AsRawSocket`) | **Not OK**: use the crate API |

On a shim the pollable object is readable exactly while the counter is
non-zero. Never write code that reads or writes it directly.

Check at compile time which one you have with `cfg` on `target_os`. The crate
itself uses an internal `cfg(gk_native)` from its `build.rs`; it is not
visible to your crate.

## 2. Golden rules (all platforms)

1. **Read and write only through the crate**: `GkEventFd::read`/`write`,
   `io::Read`/`io::Write` on `GkEventFd`, the `compat` functions, or the C
   `gk_*` functions. This is portable; raw syscalls are not.
2. **Use the `EFD_*` constants or `EfdFlags`, never numbers.** Flag values
   differ per OS (FreeBSD's `EFD_NONBLOCK` is `0x4`, Linux's is `0o4000`).
3. **Share with `Arc<GkEventFd>` or `try_clone()`.** In C-style code duplicate
   with `eventfd_dup`/`eventfd_dup2`/`eventfd_dup3` (`gk_dup*`). See section 5
   for raw `dup()` on shims.
4. **Share with other processes the Linux way** (section 6): `fork()` shares
   it automatically on unix; spawned children get it via
   `export_inheritable()` + `GkEventFd::import(token)`; unrelated processes
   via `send_to`/`recv_from` over a `UnixStream` (unix) or `export_to(pid)` +
   `import` (Windows). On shims, plain fd inheritance without a token does
   not carry the counter.
5. **Close by dropping** the `GkEventFd` (or `eventfd_close`/`gk_eventfd_close`
   in the C-style APIs). Never `close(2)` a shim fd yourself.
6. Write-readiness (`POLLOUT`) is not reported on shims. Register for
   **readable** only.

## 3. Semantics (identical everywhere)

| Operation | Result |
|---|---|
| `write(n)` | adds `n` to the counter |
| `write(u64::MAX)` | `ErrorKind::InvalidInput` (`EINVAL`) |
| `write` past `EFD_MAX` (`u64::MAX - 1`) | blocks, or `WouldBlock` (`EAGAIN`) if non-blocking |
| `write(0)` | no-op, does not make it readable |
| `read()` normal mode | returns the counter, resets it to 0 |
| `read()` with `EFD_SEMAPHORE` | returns 1, decrements by 1 |
| `read()` when counter is 0 | blocks, or `WouldBlock` (`EAGAIN`) if non-blocking |
| `io::Read`/`io::Write` buffer < 8 bytes | `InvalidInput` (`EINVAL`) |
| `set_nonblocking` | shared by all clones, like `O_NONBLOCK` |

## 4. Rust recipes

```toml
[dependencies]
adaptif-gatotkaca-eventfd = "0.3"                       # sync API
# adaptif-gatotkaca-eventfd = { version = "0.3", features = ["mio"] }
```

### Blocking wakeup between threads (all platforms)

```rust
use adaptif_gatotkaca_eventfd::{EfdFlags, GkEventFd};
use std::sync::Arc;

let efd = Arc::new(GkEventFd::new(0, EfdFlags::NONE)?);
let tx = Arc::clone(&efd);
std::thread::spawn(move || tx.write(1).unwrap());
let n = efd.read()?; // blocks until the write
```

### Non-blocking, drain-until-WouldBlock (all platforms)

```rust
let efd = GkEventFd::new(0, EfdFlags::NONBLOCK)?;
loop {
    match efd.read() {
        Ok(n) => handle(n),
        Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
        Err(e) => return Err(e),
    }
}
```

### Semaphore (work-queue tokens)

```rust
let sem = GkEventFd::new(0, EfdFlags::SEMAPHORE)?;
sem.write(3)?;          // three tokens
assert_eq!(sem.read()?, 1); // each read takes one
```

### mio event loop (feature `mio`, all platforms)

```rust
let mut efd = GkEventFd::new(0, EfdFlags::NONBLOCK)?;
poll.registry().register(&mut efd, Token(0), Interest::READABLE)?;
// on event: read until WouldBlock (mio is edge-triggered)
```

- Always create mio-registered eventfds with `EfdFlags::NONBLOCK`.
- **Windows:** read through the *same* `GkEventFd` handle you registered.
  The Windows shim re-arms mio's readiness only for the handle that did the
  read. Give other threads a `try_clone()` for **writing**.
- Clones get their own descriptor, so registering several clones in one
  `Poll` with different tokens is fine.

### tokio

tokio is not a dependency of this crate; use it from your own crate.

- **Unix (native and shim):** wrap in `tokio::io::unix::AsyncFd` with
  `Interest::READABLE`, await `readable()`, then
  `guard.try_io(|inner| inner.get_ref().read())`. See `README.md` and
  `examples/tokio_async.rs`.
- **Windows:** tokio cannot register foreign sockets. Do the blocking `read()`
  inside `tokio::task::spawn_blocking`, or drive it with mio yourself.

### Platform-specific handles

```rust
#[cfg(unix)]
let fd = std::os::fd::AsRawFd::as_raw_fd(&efd);         // poll/kqueue/epoll: readable only
#[cfg(windows)]
let s = std::os::windows::io::AsRawSocket::as_raw_socket(&efd); // WSAPoll/select: readable only
```

`From<OwnedFd>`, `Into<OwnedFd>`, `IntoRawFd` and `FromRawFd` exist **only on
native platforms**. Don't use them in portable code.

## 5. C and C-style APIs

### From Rust: `adaptif_gatotkaca_eventfd::compat`

`<sys/eventfd.h>`-style functions that return `-1` and set `errno`:
`eventfd(initval, flags)`, `eventfd_read(fd, *mut eventfd_t)`,
`eventfd_write(fd, value)`, `eventfd_close(fd)`, plus `eventfd_dup(fd)`,
`eventfd_dup2(old, new)` and (unix) `eventfd_dup3(old, new, flags)`, which
behave like `dup(2)`/`dup2(2)`/`dup3(2)` (new descriptor, same counter;
`dup`/`dup2` clear close-on-exec). On native platforms they pass
straight through to libc (`eventfd_write_buf` passes 8 bytes of a longer
buffer). On shims the returned `int` is a crate-managed
descriptor (on Windows a synthetic number, not a SOCKET). Use them only when
porting C-shaped code; prefer `GkEventFd` otherwise.

### From C: feature `ffi` + `include/adaptif_gatotkaca_eventfd.h`

Build the static library:

```sh
cargo rustc --release --features ffi --crate-type staticlib
cargo rustc --release --features ffi --crate-type staticlib -- --print native-static-libs  # link flags
```

Then `#include "adaptif_gatotkaca_eventfd.h"` (compile with `-Iinclude`) and
link `target/release/libadaptif_gatotkaca_eventfd.a`
(`adaptif_gatotkaca_eventfd.lib` on MSVC) plus the libraries printed above.

- The header gives you the `<sys/eventfd.h>` interface: `eventfd()`,
  `eventfd_read()`, `eventfd_write()`, `eventfd_t`, `EFD_*`. On native
  platforms it includes the system `<sys/eventfd.h>`; elsewhere it maps those
  names to the exported `gk_*` symbols. Define `GK_EVENTFD_NO_COMPAT_NAMES` to
  get only the `gk_` names.
- Exported symbols are always `gk_`-prefixed (`gk_eventfd`,
  `gk_eventfd_read`, `gk_eventfd_write`, `gk_eventfd_close`, ...), so they
  never clash with libc.
- **Raw `read`/`write`/`close`/`dup` in ported Linux C code:** define
  `GK_EVENTFD_WRAP_IO` before including the header. On shim platforms
  `read`, `write`, `close`, `dup`, `dup2` and `dup3` (on Windows `_read`,
  `_write`, `_close`, `_dup`, `_dup2` and their POSIX aliases; no `dup3`) are
  redirected to `gk_read`/`gk_write`/`gk_close`/`gk_dup`/`gk_dup2`/`gk_dup3`.
  Those apply eventfd rules to crate eventfds and forward every other
  descriptor to the real function. On native platforms the macro does
  nothing. It only affects code compiled with the header, not prebuilt
  libraries.
- **Duplicating from C:** `gk_dup`, `gk_dup2`, `gk_dup3` (unix) give a new
  descriptor on the same counter; close each copy separately.
  - macOS/BSD shim: a raw `dup()`/`fcntl(F_DUPFD)` copy is recognised by its
    pipe the first time it reaches a `gk_*`/`compat` call. The eventfd ends
    when every descriptor the crate knows is closed, so pass raw copies to
    the crate (or use `gk_dup`) before closing the original.
  - Windows: descriptors are synthetic numbers `>= 65536`. `gk_dup2` only
    accepts targets in that range and returns `0` on success (like `_dup2`);
    the CRT's own `_dup` cannot copy them.
- **Polling from C:** on unix `poll()` the returned fd for `POLLIN`. On
  Windows get the socket with `gk_eventfd_socket(fd)` and use `WSAPoll`.
- Close with `eventfd_close`/`gk_eventfd_close` (or `close` under
  `GK_EVENTFD_WRAP_IO`).

`examples/c/smoke.c` is a working example of all of the above.

## 6. Sharing with other processes (all OS, modelled on Linux)

| Linux way | Call | Notes |
|---|---|---|
| `fork()` | nothing | unix only; Windows has no `fork` |
| child inherits the fd across `exec` / spawn | parent: `let export = efd.export_inheritable()?;` pass `export.token()` (env var), spawn, `drop(export)`. Child: `unsafe { GkEventFd::import(&token) }` | every child spawned while `export` lives inherits the copies |
| fd passed to an unrelated process (`SCM_RIGHTS`) | unix: `efd.send_to(&stream)` / `GkEventFd::recv_from(&stream)` on a connected `UnixStream` | don't interleave other writes on that stream with it |
| (Windows equivalent of the above) | `let token = efd.export_to(pid)?;` send the text, `unsafe { GkEventFd::import(&token) }` there | needs `PROCESS_DUP_HANDLE` on the target |

- **Uniform API (recommended):** `GkProcess` does the above with the same
  code on every OS. Parent: `let (child, mut peer) = GkProcess::spawn(&mut cmd)?;
  peer.send(&efd)?;` Child: `let efd = GkProcess::from_parent()?.recv()?;`
  Unrelated processes: `GkListener::bind(name)?.accept()?` /
  `GkProcess::connect(name)?`, then `send`/`recv` (to keep other users
  out: `GkListener::bind_with(name, ListenerAccess::CurrentUser)`, below).
  Unix: unix socket
  (`$TMPDIR/gkefd-<name>.sock`); Windows: named pipe `\\.\pipe\gkefd-<name>`
  with the peer's pid recorded. `recv` is safe (no `unsafe import`). On
  Windows keep the sending `GkProcess` alive until the peer has received.
  unix: a `spawn` whose child exits before connecting fails with
  `BrokenPipe` (C: `EPIPE`, after `gk_process_expect_pid`).
- After sharing, both processes use one counter: writes, blocking reads,
  readiness and `set_nonblocking` work across them. Data written before
  `efd.write()` is visible to the process whose `efd.read()` sees that write,
  so the eventfd can be a doorbell for shared memory.
- On native platforms the token is `gkefd1:n:<fd>`: an inheritable copy of
  the kernel eventfd, usable directly by a child that doesn't use this crate.
  On shims the token names several descriptors and only `import` can use it.
- `import` is `unsafe`: it takes ownership of what the token names. One import
  per token, in the process it was made for. Bad tokens fail
  (`InvalidInput`/`InvalidData`) without closing anything. Imported and
  received descriptors are close-on-exec again.
- `recv_from` rejects (and closes) a message from a different backend kind,
  e.g. a native Linux sender with a `force-shim` receiver.
- C: `gk_eventfd_export_inheritable` (then `gk_eventfd_export_release` after
  spawning), `gk_eventfd_import`, `gk_eventfd_send`/`gk_eventfd_recv` (unix),
  `gk_eventfd_export_to` (Windows); token buffers of `GK_EVENTFD_TOKEN_MAX`.
- C process API (opaque `gk_process *` / `gk_listener *`, NULL or -1 +
  errno on failure): `gk_listener_bind`/`accept`/`free`,
  `gk_process_connect`, `gk_process_from_parent`, `gk_process_send(p, fd)`,
  `gk_process_recv(p)` -> fd, `gk_process_free`. To spawn:
  `gk_process_for_child(buf, len)` gives the value for the child's
  `GK_EVENTFD_PARENT` (`GK_EVENTFD_PARENT_ENV`); spawn it yourself, then
  optionally `gk_process_expect_pid(p, pid)` (unix: a child that exits
  before connecting then fails the call with `EPIPE`) and
  `gk_process_send`. See
  `examples/c/process.c`.
- **Byte messages (0.3.1):** `peer.send_bytes(&[u8])` /
  `peer.recv_bytes(&mut Vec<u8>) -> len` on the same `GkProcess`, 0 to
  `process::BYTES_MAX` (64 KiB) bytes; more is `InvalidInput` (nothing
  sent). Bytes and objects may be mixed and arrive in order, but ask for
  the right kind: the wrong one is `InvalidData` and is consumed (an
  object's descriptors closed), so the connection stays in sync. One
  sending thread per connection. Frame: 8-byte tag `gkbyt1:b`, `u32` LE
  length, bytes (Windows: inside the pipe's `u32`-length frame).
- **`peer.peer_pid() -> Option<u32>`** on every OS (Windows `pid()` is the
  same), read when the connection is made: Linux/Android `SO_PEERCRED`,
  macOS/iOS `LOCAL_PEERPID`, FreeBSD 13+ `LOCAL_PEERCRED` (`cr_pid`),
  NetBSD `LOCAL_PEEREID`, OpenBSD `SO_PEERCRED`, illumos `getpeerucred`,
  Windows the pipe's client/server pid; `None` on DragonFly and before a
  spawned child has connected.
- **Lifeline (unix):** `GkProcess: AsFd + AsRawFd`. Poll it for readable:
  a message arrived, or EOF once the peer closed or exited. Never read or
  write it yourself. For a not-yet-connected `spawn` it is the private
  listening socket: exchange a message first, then register it.
- C: `gk_process_send_bytes(p, buf, len)`,
  `gk_process_recv_bytes(p, buf, cap)` -> len (`EMSGSIZE` if `cap` is too
  small, message kept; `GK_PROCESS_BYTES_MAX`; `EINVAL` wrong kind; `EIO`
  at EOF), `gk_process_peer_pid(p)` (0 = unknown), `gk_process_fd(p)`
  (unix; completes a pending child connection first).
- **Restricting who may connect (0.3.2):**
  `GkListener::bind_with(name, ListenerAccess::CurrentUser)` (`bind` is
  `bind_with(name, ListenerAccess::Default)`, the OS defaults). Windows:
  every pipe instance, the first and each later one, is created with the
  protected DACL `D:P(A;;FA;;;<user SID>)` (no window where the pipe is
  open to others; other users' `connect` gets `PermissionDenied`). Unix:
  the socket file becomes `0600` and `accept` closes connections whose
  peer's effective uid differs (also `root`; all of them where the OS
  can't tell the peer's uid). Put the socket in a `0700` directory of
  yours if the directory matters too. C: `gk_listener_bind_ex(name,
  GK_LISTENER_ACCESS_CURRENT_USER)` (`GK_LISTENER_ACCESS_DEFAULT`; other
  values `EINVAL`).
- **Liveness and zombies (0.3.2):** wherever the crate asks whether another
  process is alive (`peer_gone()`, blocking channel calls noticing a dead
  peer, the shims' takeover of a lock whose holder died), a process that
  has exited but not been reaped by its parent (a zombie) counts as dead:
  own children via `waitid(WNOWAIT)` (as before), others on Linux/Android
  (`/proc/<pid>/stat` state `Z` with one thread, or `X`), macOS/iOS
  (`proc_pidinfo` no longer sees it), FreeBSD (`kinfo_proc.ki_stat`),
  NetBSD (`kinfo_proc2.p_stat`). OpenBSD, DragonFly, illumos: a zombie
  still counts as alive until reaped, so reap children promptly there.
  Windows: an exited process is dead even while handles keep it.
  A channel peer in another PID namespace (Linux containers) is not
  looked up: only its closing is noticed, not its death. While an end is
  in transit to another process it has no owner, so that process dying
  before it receives the end is not noticed either.
- **`process_alive(pid) -> bool` (0.3.3)** is that check, public
  (`adaptif_gatotkaca_eventfd::process_alive`; C `int
  gk_process_alive(uint32_t pid)`, 1/0). `false` only on evidence of exit
  or non-existence; `true` while running **and whenever the OS can't
  tell** (`EPERM` for another user's process whose state the OS won't
  show, Windows access denied, pid 0, unix pid > `i32::MAX`). Own children
  are never reaped by it (`WNOWAIT`). Use it instead of your own
  `kill(pid, 0)` / `waitid` / `OpenProcess` code; a pid may be reused once
  its process is reaped (Windows: once no handle is open).
- mio on Windows: each process should read (drain) its own registered handle;
  use one eventfd per waiting side.

## 6a. Channels (`GkChannel`)

- `let (mut tx, mut rx) = GkChannel::new()?;` or
  `GkChannel::with_options(ChannelOptions { capacity, max_message, bulk_capacity, chunk, huge_pages })`
  (`huge_pages: HugePages::{Off, Prefer, Require}`, as in 6b; default Off).
  Defaults: message ring 1 MiB, bulk ring 4 MiB, 64 KiB messages and chunks
  (Windows: 256 KiB / 1 MiB rings). Rings: powers of two >= 64;
  `max_message <= capacity / 2 - 8`; `chunk <= bulk_capacity / 2 - 32`.
- Two independent lanes, NOT ordered relative to each other:
  - messages: `tx.send(&[u8])`, `tx.reserve(len)?` + `slot.commit(n)`;
    `rx.recv(&mut buf)` (`InvalidInput` if `buf` too small, message stays;
    `rx.next_len()` peeks), `rx.recv_vec`, `rx.recv_with(|msg| ..)`.
  - bulk (any size): `tx.send_bulk(&data)? -> id` (blocks until queued),
    `tx.bulk_writer(Some(len) | None)?` (`io::Write`, `finish()`),
    `rx.recv_bulk_vec(&mut vec, limit)? -> id` (non-blocking: `WouldBlock` only
    before a transfer starts, then it waits for the rest), `rx.bulk_reader()?`
    (`io::Read`, `id()`, `len()`, `for_each_chunk`). Link lanes by sending
    the transfer id as a message.
  - kinds: every message and transfer has a `u16` kind chosen by the
    application (`0` = `KIND_UNSPECIFIED`, what the plain calls send).
    `tx.send_kind(k, msg)`, `tx.reserve_kind(k, len)`,
    `rx.recv_kind(&mut buf) -> (k, len)`, `rx.recv_vec_kind`,
    `rx.recv_with_kind(|k, msg| ..)`, `rx.next_kind() -> Option<(k, len)>`;
    bulk: `tx.send_bulk_kind(k, &data)`, `tx.bulk_writer_kind(k, len)`,
    `rx.recv_bulk_vec_kind(..) -> (k, id)`, `BulkReader::kind()`.
- One sender, one receiver; ends are not `Clone`. For several sending
  threads use a multi-producer channel (6a-mp below), not a `Mutex<GkSender>`.
- Errors: `WouldBlock` (non-blocking; bulk writes may be partial),
  `BrokenPipe` (other end gone, or its process died; after draining),
  `ConnectionAborted` (the sender abandoned a transfer: unfinished
  `BulkWriter` dropped), `InvalidData` (length mismatch or corruption),
  `InvalidInput` (sizes, limit), `PermissionDenied` (end owned by another
  process).
- Event loops: register the end (mio `Source`, `AsFd`/`AsSocket`, tokio
  `AsyncFd` on unix) for READABLE. Readiness guarantees (since 0.3):
  a fresh channel's receiver starts out waiting, so the first message wakes
  it even if it never called `recv`; only a call returning `WouldBlock`
  clears readiness, so stopping early (a budget) keeps it readable; when one
  lane returns `WouldBlock` while the other holds data, the doorbell is rung
  again. Drain with `rx.recv_batch(max, |kind, msg| ..)`: waits only for the
  first message, frees the batch's space and wakes the sender once (a panic
  in the callback leaves the message it panicked on queued). Non-blocking
  users notice a dead peer with `peer_gone()` (`peer_pid()` names it);
  not for a peer in another PID namespace (only its closing is seen), and
  not while the end is in transit (watch the `GkProcess` connection).
  To serve messages mid-transfer, `pause()` the
  `BulkReader` (resume with `rx.bulk_reader()`) or `BulkWriter` (resume with
  `tx.resume_bulk()`); dropping them instead discards / abandons the
  transfer.
- Across processes: `GkProcess::send(&end)` + `recv_as::<GkReceiver>()` /
  `recv_as::<GkSender>()` (all OS); unix also `end.send_to(&stream)` /
  `GkReceiver::recv_from(&stream)`. The sending process's copy is detached.
  After `fork()`: the keeping process calls `claim()`, the other
  `detach()`es its copy. Not shared via `export_inheritable`/`import`.
- C: `gk_channel_options_default`, `gk_channel_new(&opts | NULL, &tx, &rx)`,
  `gk_sender_send`, `gk_receiver_recv`, `gk_receiver_next_len`,
  `gk_sender_send_bulk`, `gk_sender_bulk_begin`/`_write`/`_finish`/`_abort`,
  `gk_receiver_bulk_begin`/`_read`/`_end`, kind variants
  `gk_sender_send_kind`, `gk_receiver_recv_kind(rx, &kind, ..)`,
  `gk_receiver_next_kind`, `gk_sender_send_bulk_kind`,
  `gk_sender_bulk_begin_kind`, `gk_receiver_bulk_begin_kind`
  (`GK_KIND_UNSPECIFIED` = 0), `gk_*_set_nonblocking`,
  `gk_*_claim`, `gk_*_detach`, `gk_*_free`, `gk_sender_fd`/`gk_receiver_fd`
  (unix), `gk_*_socket` (Windows), `gk_process_send_sender`/`_receiver`,
  `gk_process_recv_sender`/`_receiver`; errno `EAGAIN`, `EPIPE`, `EMSGSIZE`,
  `EACCES`, `ECONNABORTED`. See `examples/c/channel.c`.
  Also `gk_receiver_recv_batch(rx, max, gk_recv_fn, ctx)` and
  `gk_sender_peer_gone` / `gk_receiver_peer_gone`.

### 6a-mp. Multi-producer channels (`GkMpSender`)

- `let (tx, mut rx) = GkChannel::new_mpsc()?;` /
  `GkChannel::mpsc_with_options(opts)`. `tx: GkMpSender` is
  `Clone + Send + Sync`; methods take `&self`. The receiver is a plain
  `GkReceiver`.
- Messages are lock-free (CAS-reserve, copy, publish the header). Per
  thread FIFO; threads interleave in reservation order. `send`/`reserve`
  block when full (unless `set_nonblocking(true)`, shared by all clones);
  `try_send`/`try_reserve` never block (`WouldBlock`, then the sender's
  `AsFd`/`AsSocket` becomes readable when space is freed; no mio `Source`).
  `reserve_kind(k, len)` + `MpSendSlot::commit(n)` writes in place; a
  dropped slot becomes padding. Don't hold a slot long: later messages of
  other threads wait behind it.
- Bulk: `tx.bulk()` locks the bulk lane (`send_bulk[_kind]`,
  `bulk_writer[_kind]`, `resume_bulk`), one transfer at a time.
- All clones belong to one process (the owner). Producers in several
  processes are not supported: give each process its own channel. Hand the
  end over with `GkProcess::send(&tx)` + `recv_as::<GkMpSender>()`; after
  `fork`, `claim()` / `detach()` (affects every clone of that process).
  The channel closes when the last clone is dropped.
- Mode mismatch on receipt (an MPSC end received as `GkSender`, or the
  reverse): `InvalidData`, and the end is closed (the peer gets
  `BrokenPipe`).
- C: `gk_channel_new_mpsc`, `gk_mp_sender_clone`, `gk_mp_sender_send[_kind]`,
  `gk_mp_sender_try_send_kind`, `gk_mp_sender_send_bulk_kind`,
  `gk_mp_sender_set_nonblocking`, `gk_mp_sender_claim`,
  `gk_mp_sender_peer_gone`, `gk_mp_sender_fd` / `_socket`,
  `gk_mp_sender_free` / `_detach`, `gk_process_send_mp_sender` /
  `gk_process_recv_mp_sender`. Handles are thread-safe (`const`).

## 6b. Shared memory (`GkSharedMemory`)

- `let shm = GkSharedMemory::new(len)?;` (zero-filled, `len` rounded up to
  the page size; `len == 0` is `InvalidInput`) or
  `GkSharedMemory::with_options(len, SharedMemoryOptions { huge_pages, huge_page_size, populate })`.
- Access: `as_ptr()` (page-aligned), `len()`, `page_size()`, `is_huge()`,
  `unsafe as_slice()` / `unsafe as_mut_slice()` (`&self`: other threads and
  processes may write at any time; you guarantee no overlapping writer).
  Synchronise with atomics in the memory or an eventfd doorbell (writes
  before `efd.write()` are visible after the matching `efd.read()`).
- Share: `GkProcess::send(&shm)` + `recv_as::<GkSharedMemory>()` (all OS);
  unix also `shm.send_to(&stream)` / `GkSharedMemory::recv_from(&stream)`;
  `fork()` shares it with no code. Nothing is detached: both processes keep
  using it; the memory is freed when the last one drops it. Wrong kind of
  object received: `InvalidData`. Windows: keep the sending `GkProcess`
  alive until the peer has received.
- Huge pages (`HugePages::Off` default, `Prefer`, `Require`): Linux hugetlb
  needs `vm.nr_hugepages` reserved (`Prefer` otherwise asks for transparent
  huge pages); FreeBSD large pages; Windows needs the "Lock pages in memory"
  right; macOS/iOS and other unix have none. `Prefer` never fails because of
  huge pages; `Require` fails with `Unsupported`, `PermissionDenied` or
  `OutOfMemory`. Check `is_huge()`.
- `AsFd` (unix) / `AsHandle` (Windows) expose the object; don't resize it.
- Trust: validate what you read from shared memory. Size is sealed on
  Linux/Android/FreeBSD (unsealed objects are refused on receipt) and fixed
  on macOS/Windows; on NetBSD, illumos, OpenBSD and DragonFly a peer could
  shrink it (SIGBUS here), so share only with trusted processes there.
- C: `gk_shm_options_default`, `gk_shm_new`, `gk_shm_new_ex(len, &opts | NULL)`
  (`GK_HUGE_PAGES_OFF/PREFER/REQUIRE`, `huge_page_size` 0 = default),
  `gk_shm_ptr`, `gk_shm_len`, `gk_shm_page_size`, `gk_shm_is_huge`,
  `gk_shm_fd` (unix) / `gk_shm_handle` (Windows), `gk_shm_free`,
  `gk_process_send_shm`, `gk_process_recv_shm`; errno `EINVAL`, `ENOTSUP`,
  `ENOMEM`, `EPERM`/`EACCES`. See `examples/c/shared_memory.c`.

## 6c. Zero-copy pools (`GkShmPool`)

- Allocating side (one process, any thread):
  `let pool = GkShmPool::new(size)?` or
  `GkShmPool::with_options(ShmPoolOptions { size, granule, huge_pages })`
  (granule: power of two, 64 B to 1 GiB, default 4 KiB; default size
  64 MiB, 16 MiB on Windows). `pool.alloc(len)? -> ShmBlock`
  (`OutOfMemory` when nothing fits now, `InvalidInput` if it never can),
  `block.as_mut_slice()`, `block.lend(len) -> ShmLease` (16 bytes:
  `to_bytes` / `from_bytes`). Dropping an unlent block frees it.
- Borrowing side: `GkShmPoolView` (`pool.view()`, or
  `GkProcess::send(&view)` + `recv_as::<GkShmPoolView>()`, or `fork`).
  `unsafe { view.take(lease) }? -> ShmBuf` (`Deref<[u8]>`); dropping it
  gives the block back (one CAS on the shared return stack; any thread).
  `take` is unsafe: the lease must come from this pool and be taken once.
- The allocator collects returns when it needs space (and in `stats()`),
  refusing returns whose generation doesn't match (`bad_returns`).
  `unsafe pool.reclaim_all()` takes back every lent block once the borrower
  is known dead.
- After `fork`, only one process may keep allocating (the bookkeeping is
  process-local and was copied).
- C: `gk_shm_pool_options_default`, `gk_shm_pool_new`, `gk_shm_pool_alloc`,
  `gk_shm_block_ptr` / `_capacity` / `_lend` / `_free`,
  `gk_shm_pool_new_view`, `gk_shm_pool_view_take`, `gk_shm_buf_ptr` /
  `_len` / `_free`, `gk_shm_pool_view_free`, `gk_shm_pool_get_stats`,
  `gk_shm_pool_reclaim_all`, `gk_shm_pool_free`,
  `gk_process_send_shm_pool_view` / `gk_process_recv_shm_pool_view`.
  See `examples/c/mpsc_pool.c`.

## 7. Per-platform checklists

**Linux / Android / FreeBSD 13+ / NetBSD 10+ / illumos (native)**
- Everything works, including raw syscalls, `epoll`/`kqueue`, `fork()`
  sharing, and passing the fd to other processes (section 6's calls are thin
  wrappers over fd inheritance and `SCM_RIGHTS`).
- FreeBSD 12 and NetBSD 9 lack `eventfd`; the crate does not support them.
- Raw `write(2)` on the descriptor follows the running kernel: Linux 6.9 and
  later want exactly 8 bytes (`EINVAL` otherwise). The crate's own calls
  accept 8 or more everywhere.

**macOS / iOS / OpenBSD / DragonFly (pipe shim)**
- Poll the fd with `kqueue` (`EVFILT_READ`), `poll`, `select` or mio.
- Each `GkEventFd` uses 4 fds (shared memory object, pipe read and write
  ends, its own pollable dup), plus 1 per clone. Size `RLIMIT_NOFILE`
  accordingly.
- `fork()` shares the counter: it lives in an unnamed shared memory object,
  guarded by a cross-process spinlock. Parent and child see each other's
  writes, blocking reads wake across processes, and `set_nonblocking` is
  shared (as `O_NONBLOCK` is on Linux).
- If a process dies while holding that lock (only possible mid-operation, e.g.
  `SIGKILL`), the next caller takes it over and repairs readiness, also
  while the dead holder is an unreaped zombie (since 0.3.2; on macOS and
  iOS; on OpenBSD and DragonFly only once its parent reaps it).
- After `exec` or for unrelated processes, share explicitly (section 6):
  plain inherited fds without a token don't carry the counter.
- Not async-signal-safe: don't call into an eventfd from a signal handler
  that may have interrupted an operation on the same eventfd.
- After `fork()` in a multithreaded program, the usual rule applies: the child
  should only use the eventfd itself (its operations don't allocate), not
  the compat registry, until it calls `exec`.

**Windows (socket-pair shim)**
- Uses a loopback TCP connection per eventfd. Each eventfd costs 2 sockets
  plus 1 per clone, and closed pairs sit in `TIME_WAIT`. Don't create and
  destroy thousands per second; reuse them.
- The eventfd's own handles are always non-inheritable, with or without
  `EFD_CLOEXEC`. Share with other processes explicitly (section 6); the same
  cross-process lock and dead-holder takeover as on the unix shim apply.
- Use `WSAPoll`/`select`/mio for readiness. tokio needs `spawn_blocking`.
- Third-party firewalls and antivirus that filter loopback traffic can delay
  or break readiness.

## 8. Verifying changes to this crate (no CI; run manually)

Code style and lints are part of the crate:

- `rustfmt.toml`: `max_width = 140`, `use_small_heuristics = "Max"`. Run
  `cargo fmt` after every edit.
- `Cargo.toml` `[lints]`: `unsafe_op_in_unsafe_fn` and `missing_docs`
  (rust), `undocumented_unsafe_blocks` and `missing_safety_doc` (clippy).
  Every `unsafe` block needs its own `// SAFETY:` comment (one comment does
  not cover several blocks), every `unsafe fn` a `# Safety` section, every
  public item a doc comment. Clippy runs with `-D warnings`.

```sh
cargo fmt --check
cargo clippy --all-targets --features mio,ffi -- -D warnings
cargo test --features mio                      # macOS: exercises the pipe shim
cargo test --features ffi --lib

# Type-check other targets (rustup target add <triple> first)
for t in x86_64-unknown-linux-gnu x86_64-pc-windows-msvc x86_64-unknown-freebsd \
         x86_64-unknown-netbsd x86_64-unknown-illumos; do
  cargo clippy --target $t --all-targets --features mio,ffi -- -D warnings
done

# Real Linux run, native and shim vs kernel (Docker, e.g. via `colima start`)
docker run --rm -v "$(pwd)":/w -w /w -v cargo-cache:/usr/local/cargo/registry \
  -e CARGO_TARGET_DIR=/w/target/docker rust:latest \
  bash -c 'cargo test --features mio && cargo test --features force-shim,mio'
```

- `force-shim` makes Linux use the pipe shim. `tests/differential.rs` then
  compares it against the kernel eventfd with random operation sequences.
  Run this after any change to `src/sys/shm.rs` (shared by the unix and
  Windows shims) or `src/sys/unix_shim.rs`.
- Channel lane logic (single- and multi-producer) and the pool's buddy
  allocator under Miri (nightly):
  `cargo +nightly miri test --lib channel::lane` and
  `cargo +nightly miri test --lib -- pool::tests::buddy pool::tests::lease`.
- C examples: build the static library
  (`cargo rustc --release --features ffi --crate-type staticlib`) and
  compile/run each `examples/c/*.c` with
  `cc -std=c11 -Wall -Wextra -Werror -Iinclude <file> target/release/libadaptif_gatotkaca_eventfd.a -lpthread -lm`.
- Channel benchmark: `cargo run --release --example channel_bench`.
- Windows tests only run on a Windows machine:
  `cargo test --features mio,ffi`. `tests/windows_share.rs` and the
  sharing tests in `src/sys/windows.rs` re-run the test binary as a child
  process.
- Commit messages: no `Co-Authored-By` lines.
