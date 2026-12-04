# adaptif-gatotkaca-eventfd

[![crates.io](https://img.shields.io/crates/v/adaptif-gatotkaca-eventfd.svg)](https://crates.io/crates/adaptif-gatotkaca-eventfd)
[![docs.rs](https://docs.rs/adaptif-gatotkaca-eventfd/badge.svg)](https://docs.rs/adaptif-gatotkaca-eventfd)
![MSRV 1.85](https://img.shields.io/badge/MSRV-1.85-blue)
[![license](https://img.shields.io/crates/l/adaptif-gatotkaca-eventfd.svg)](#license)

Developed and maintained by **[PT Adaptif Sinergi Dinamis](https://adaptif.co.id/)**.

**A cross-platform `eventfd(2)` with full Linux semantics on every OS.**

`GkEventFd` is a 64-bit kernel-style event counter you can poll. On Linux, Android, FreeBSD 13+, NetBSD 10+ and illumos
it *is* the kernel eventfd. On macOS, iOS, OpenBSD, DragonFly and Windows it is a
faithful shim: a user-space counter paired with a pollable descriptor that is
readable exactly while the counter is non-zero. So it plugs into `poll`,
`kqueue`, `select`, `WSAPoll`, mio and tokio.

On top of it come [`GkChannel`](#channels-gkchannel), a fast one-way channel
through shared memory (messages plus bulk transfers of any size), and
[`GkSharedMemory`](#shared-memory-gksharedmemory), shared memory with optional
huge pages. All of them can be handed to other processes with one API on
every OS.

It also ships a `<sys/eventfd.h>`-style `compat` module and an optional C ABI.
C code written for Linux eventfd can be ported with almost no changes.

## Platforms and backends

| Platform | Backend | Pollable object | Raw-fd conversions |
|---|---|---|---|
| Linux, Android, FreeBSD 13+, NetBSD 10+, illumos | the kernel `eventfd(2)` (no shim) | the eventfd itself (`AsFd`, `AsRawFd`) | `From<OwnedFd>`, `Into<OwnedFd>`, `IntoRawFd`, `FromRawFd` |
| macOS, iOS, OpenBSD, DragonFly | counter in shared memory (cross-process spinlock) + non-blocking pipe | read end of the pipe (`AsFd`, `AsRawFd`) | — |
| Windows | counter in a shareable memory section (cross-process spinlock) + loopback TCP socket pair | read socket (`AsSocket`, `AsRawSocket`) | — |

On the shim backends the pipe or socket holds exactly one byte iff the counter
is greater than zero. That byte only signals readiness. The value itself lives
in the counter, so always read and write through this crate (see
[Limitations](#limitations)).

## Quick start

```toml
[dependencies]
adaptif-gatotkaca-eventfd = "0.3"
```

```rust
use adaptif_gatotkaca_eventfd::{EfdFlags, GkEventFd};

fn main() -> std::io::Result<()> {
    let efd = GkEventFd::new(0, EfdFlags::NONBLOCK)?;

    efd.write(2)?;
    efd.write(3)?;
    assert_eq!(efd.read()?, 5); // read returns the sum and resets to 0
    assert_eq!(efd.read().unwrap_err().kind(), std::io::ErrorKind::WouldBlock);

    // Semaphore mode: each read returns 1 and decrements.
    let sem = GkEventFd::new(2, EfdFlags::SEMAPHORE | EfdFlags::NONBLOCK)?;
    assert_eq!(sem.read()?, 1);
    assert_eq!(sem.read()?, 1);
    assert!(sem.read().is_err());

    // Handles are Send + Sync; try_clone() works like dup(2).
    let other = efd.try_clone()?;
    std::thread::spawn(move || other.write(1).unwrap()).join().unwrap();
    assert_eq!(efd.read()?, 1);
    Ok(())
}
```

Other API:

- `GkEventFd::with_raw_flags(initval, EFD_NONBLOCK | EFD_CLOEXEC)` takes raw
  C `EFD_*` bits. Unknown bits fail with `EINVAL`.
- `set_nonblocking(bool)` / `is_nonblocking()`. Like `O_NONBLOCK`, the mode is
  shared by all clones.
- `io::Read` and `io::Write` are implemented for `GkEventFd` and
  `&GkEventFd`. They use 8-byte native-endian buffers, as with `read(2)` and
  `write(2)` on a real eventfd.

## mio

Enable the `mio` feature. `GkEventFd` then implements `mio::event::Source`.

```rust
use adaptif_gatotkaca_eventfd::{EfdFlags, GkEventFd};
use mio::{Events, Interest, Poll, Token};
use std::io::ErrorKind;

fn main() -> std::io::Result<()> {
    let mut poll = Poll::new()?;
    let mut efd = GkEventFd::new(0, EfdFlags::NONBLOCK)?;
    poll.registry().register(&mut efd, Token(0), Interest::READABLE)?;

    let notifier = efd.try_clone()?;
    std::thread::spawn(move || notifier.write(42).unwrap());

    let mut events = Events::with_capacity(8);
    loop {
        poll.poll(&mut events, None)?;
        for event in &events {
            if event.token() == Token(0) {
                match efd.read() {
                    Ok(n) => {
                        println!("woken with {n}");
                        return Ok(());
                    }
                    Err(e) if e.kind() == ErrorKind::WouldBlock => {}
                    Err(e) => return Err(e),
                }
            }
        }
    }
}
```

mio is edge-triggered, so keep reading until `WouldBlock`. In normal mode a
single read drains the counter. In semaphore mode, loop.

## tokio (Unix)

On Unix, wrap the eventfd in `tokio::io::unix::AsyncFd`. This needs tokio's
`net` feature and tokio 1.53.3+ (or 1.51.6+ LTS) for `AsyncFd::register*`;
on older tokio use the now-deprecated `AsyncFd::new`.

```rust
use adaptif_gatotkaca_eventfd::{EfdFlags, GkEventFd};
use std::sync::Arc;
use tokio::io::{Interest, unix::AsyncFd};

#[tokio::main]
async fn main() -> std::io::Result<()> {
    let efd = GkEventFd::new(0, EfdFlags::NONBLOCK)?;
    // SAFETY: GkEventFd owns its fd until dropped and always returns the same one.
    let efd = Arc::new(unsafe { AsyncFd::register_with_interest(efd, Interest::READABLE) }?);

    let notifier = Arc::clone(&efd);
    std::thread::spawn(move || notifier.get_ref().write(7).unwrap());

    loop {
        let mut guard = efd.readable().await?;
        match guard.try_io(|inner| inner.get_ref().read()) {
            Ok(value) => {
                println!("got {}", value?);
                return Ok(());
            }
            Err(_would_block) => continue, // readiness cleared, wait again
        }
    }
}
```

On Windows, use the `mio` feature with your own mio-based reactor, or poll the
socket returned by `AsSocket`.

## Sharing with other processes

An eventfd can be shared with other processes on every OS, following the
three ways Linux shares one. Afterwards the processes share one counter:
writes, blocking reads and readiness (`poll`/`kqueue`/`WSAPoll`/mio) work
across them, which makes it a cross-process doorbell, for example next to a
shared memory area.

| Linux way | This crate | Linux & other native | macOS & other unix shims | Windows |
|---|---|---|---|---|
| `fork()` | nothing to do | kernel | shared memory page | no `fork` |
| fd inherited by a spawned / `exec`'d child | `export_inheritable()` + `GkEventFd::import(token)` | the eventfd itself | shared memory + pipe fds | section + sockets |
| fd passed to an unrelated process (`SCM_RIGHTS`) | `send_to(&UnixStream)` + `GkEventFd::recv_from(&UnixStream)` | the eventfd itself | shared memory + pipe fds | `export_to(pid)` + `import(token)` |

Memory ordering: writes a process makes before `efd.write()` are visible to
the process whose `efd.read()` observes that write (a syscall on Linux, the
shim's cross-process lock elsewhere), so the eventfd can guard data in
shared memory.

### One API for every OS: `GkProcess`

`GkProcess` is a connection to another process that eventfds can be sent
over, with the same code on Linux, macOS and Windows. Underneath it is a
unix socket (descriptors travel with `SCM_RIGHTS`) or, on Windows, a named
pipe that records the peer's process id so the peer can pull the handles
into itself. It is a thin layer over the per-OS calls below, which stay
available.

```rust,no_run
use adaptif_gatotkaca_eventfd::{EfdFlags, GkEventFd, GkListener, GkProcess};
use std::process::Command;

fn main() -> std::io::Result<()> {
    // A spawned child:
    let efd = GkEventFd::new(0, EfdFlags::NONE)?;
    let (mut child, mut worker) = GkProcess::spawn(&mut Command::new("./worker"))?;
    worker.send(&efd)?;
    let rung = efd.read()?; // woken by the worker
    child.wait()?;

    // ... and in the worker: GkProcess::from_parent()?.recv()?

    // Unrelated processes meet by name ($TMPDIR/gkefd-doorbell.sock on unix,
    // \\.\pipe\gkefd-doorbell on Windows):
    let listener = GkListener::bind("doorbell")?;
    let mut peer = listener.accept()?; // the other side: GkProcess::connect("doorbell")?
    peer.send(&efd)?;
    Ok(())
}
```

`recv` is safe on every OS: received descriptors are always fresh ones this
process owns.

#### Byte messages, the peer's pid and the connection as a lifeline (0.3.1)

The same connection carries small byte messages, for a handshake or a
bootstrap, mixed with objects in the order they were sent:

```rust,no_run
use adaptif_gatotkaca_eventfd::{GkProcess, process::BYTES_MAX};

fn main() -> std::io::Result<()> {
    let mut server = GkProcess::connect("doorbell")?;
    server.send_bytes(b"HELLO v1")?; // 0..=BYTES_MAX (64 KiB) bytes
    let mut reply = Vec::with_capacity(BYTES_MAX);
    server.recv_bytes(&mut reply)?; // replaces the contents, returns the length
    let pid = server.peer_pid(); // Some(pid) where the OS can tell
    Ok(())
}
```

- `send_bytes` refuses more than `BYTES_MAX` with `InvalidInput` (nothing
  is sent). Receiving the wrong kind (`recv_bytes` when an object was sent,
  or `recv`/`recv_as` when bytes were) is `InvalidData`; the message is
  consumed (an object's descriptors closed), so the connection stays in
  sync. Don't send on one connection from several threads at once.
- `peer_pid()` names the process at the other end on every OS, read once
  when the connection is made: Linux/Android `SO_PEERCRED`, macOS/iOS
  `LOCAL_PEERPID`, FreeBSD 13+ `LOCAL_PEERCRED`, NetBSD `LOCAL_PEEREID`,
  OpenBSD `SO_PEERCRED`, illumos `getpeerucred`, Windows the named pipe's
  client/server pid. `None` before a spawned child has connected, and on
  DragonFly (no way to ask). (Windows' older `pid()` is the same method.)
- Unix: `GkProcess` implements `AsFd` / `AsRawFd`. Register the descriptor
  for **readable** with any poller: it turns readable when a message
  arrives and stays readable (EOF) once the peer closed the connection or
  exited, so the connection doubles as a lifeline. Read it only through
  the crate. For a `spawn` whose child has not connected yet the
  descriptor is the private listening socket; exchange a message first.

In C: `gk_process_send_bytes`, `gk_process_recv_bytes(p, buf, cap)`
(`EMSGSIZE` if `cap` is too small; the message is kept for the next call;
`GK_PROCESS_BYTES_MAX` always fits), `gk_process_peer_pid` (0 when
unknown) and, on unix, `gk_process_fd` (completes a pending child
connection first). See `examples/c/process.c`.

#### Only the current user may connect (0.3.2)

```rust,no_run
use adaptif_gatotkaca_eventfd::{GkListener, ListenerAccess};

fn main() -> std::io::Result<()> {
    let listener = GkListener::bind_with("doorbell", ListenerAccess::CurrentUser)?;
    let peer = listener.accept()?; // a process of this user
    Ok(())
}
```

- Windows: every instance of the named pipe (the first one and each one
  created after an `accept`) is created with the protected DACL
  `D:P(A;;FA;;;<user SID>)`: full access for the user of the process's
  token and nobody else (the default descriptor also lets Everyone and
  anonymous read). There is no moment when the pipe exists with the
  default security. Other users' `connect` fails with `PermissionDenied`.
- Unix: the socket file is made `0600` right after `bind`, and `accept`
  closes and skips connections whose peer runs as another effective user
  (`SO_PEERCRED` / `getpeereid` / `getpeerucred`), which also covers a
  connection made before the mode changed, and `root`. Where the OS can't
  tell the peer's user, every connection is refused. The directory is
  yours to choose: pass a path inside a `0700` directory to hide the
  socket too.
- `GkListener::bind(name)` is `bind_with(name, ListenerAccess::Default)`
  (the OS defaults, unchanged). C: `gk_listener_bind_ex(name,
  GK_LISTENER_ACCESS_CURRENT_USER)` (`GK_LISTENER_ACCESS_DEFAULT`; other
  values fail with `EINVAL`).

#### Is that process still running? (0.3.3)

```rust
use adaptif_gatotkaca_eventfd::process_alive;

assert!(process_alive(std::process::id()));
```

`process_alive(pid)` is the check the crate itself uses (`peer_gone()`,
blocking channel calls, the shims' lock takeover). It returns `false` only
on evidence that the process has exited or does not exist, and `true`
while it runs **and whenever the OS can't tell** (another user's process
whose state the OS won't show, a sandbox), so freeing a process's
resources on `false` never frees a live one's.

- A process that has exited but not been reaped yet (a zombie) counts as
  exited. Unix, own children: `waitid(WNOWAIT)`, which never reaps them
  (your `wait` still gets the status). Other processes: `kill(pid, 0)`
  (`ESRCH` = gone; `EPERM` = exists), then the zombie check on Linux,
  Android (`/proc/<pid>/stat`), macOS, iOS (`proc_pidinfo`), FreeBSD and
  NetBSD (`sysctl`); on OpenBSD, DragonFly and illumos a zombie counts as
  alive until reaped. Windows: `OpenProcess` and a zero-timeout wait;
  exited even while handles keep the process, access denied = alive.
- Pid 0, and on unix a pid above `i32::MAX`, is not looked up (`true`).
- A pid names whatever process carries it now: on unix a reaped pid may be
  reused, on Windows a pid stays reserved while a handle is open.
- C: `int gk_process_alive(uint32_t pid)` (1 or 0).

In C the same API uses opaque handles: `gk_listener_bind`,
`gk_listener_accept`, `gk_listener_free`, `gk_process_connect`,
`gk_process_from_parent`, `gk_process_send`, `gk_process_recv`,
`gk_process_free`. Since C has no `Command`, spawning is split in two:
`gk_process_for_child(env_value, len)` returns the waiting connection and
the value to put in the child's `GK_EVENTFD_PARENT`; spawn the child any way
you like (`fork`+`exec`, `posix_spawn`, `CreateProcess`), optionally call
`gk_process_expect_pid`, then `gk_process_send`. On Windows, keep the sending `GkProcess` alive until the other
side has received (it holds the offered section handle).

### Spawned children

```rust,no_run
use adaptif_gatotkaca_eventfd::{EfdFlags, GkEventFd};
use std::process::Command;

fn main() -> std::io::Result<()> {
    let efd = GkEventFd::new(0, EfdFlags::NONE)?;
    let export = efd.export_inheritable()?;
    let mut child = Command::new("./worker")
        .env("GK_EVENTFD", export.token())
        .spawn()?;
    drop(export); // closes this process's inheritable copies
    let value = efd.read()?; // woken by a write in the child
    child.wait()?;
    Ok(())
}
```

```rust,no_run
// In the child:
use adaptif_gatotkaca_eventfd::GkEventFd;

fn main() -> std::io::Result<()> {
    let token = std::env::var("GK_EVENTFD").expect("no token");
    // SAFETY: the token was made for this process and is imported once.
    let efd = unsafe { GkEventFd::import(&token) }?;
    efd.write(1)?;
    Ok(())
}
```

On Linux and the other native platforms the token is `gkefd1:n:<fd>`: the
child inherits a plain eventfd and could also use that number directly. While
an export is alive, every child the parent spawns inherits the copies (that
is how inheritance works on every OS); drop it right after spawning.

### Unrelated processes

On unix, pass the eventfd over a connected unix socket:

```rust,no_run
# #[cfg(unix)] fn main() -> std::io::Result<()> {
use adaptif_gatotkaca_eventfd::{EfdFlags, GkEventFd};
use std::os::unix::net::{UnixListener, UnixStream};

// Process A
let efd = GkEventFd::new(0, EfdFlags::NONBLOCK)?;
let (stream, _) = UnixListener::bind("/tmp/doorbell.sock")?.accept()?;
efd.send_to(&stream)?;

// Process B
let stream = UnixStream::connect("/tmp/doorbell.sock")?;
let efd = GkEventFd::recv_from(&stream)?;
# Ok(()) }
# #[cfg(not(unix))] fn main() {}
```

Windows can't pass handles over a socket, so the sender duplicates the
eventfd into the receiving process instead: `let token = efd.export_to(pid)?`,
send the text token over any channel (stdin, a pipe, a socket), and call
`unsafe { GkEventFd::import(&token) }` in that process.

`import` is `unsafe` like `FromRawFd`: it takes ownership of the descriptors
the token names, so import each token once, in the process it was made for.
A malformed token, or one whose descriptors are not an eventfd's, is rejected
without closing anything. In C: `gk_eventfd_export_inheritable`,
`gk_eventfd_export_release`, `gk_eventfd_import`, `gk_eventfd_send`,
`gk_eventfd_recv` (unix) and `gk_eventfd_export_to` (Windows); see the
header.

## Channels: `GkChannel`

A one-way channel between threads or processes, through shared memory, with
two eventfds as doorbells. It has two independent lanes:

- **Messages:** atomic messages of up to `max_message` bytes (including
  zero), delivered whole and in order. Blocking or non-blocking.
- **Bulk transfers:** data of any size, sliced into chunks and reassembled,
  or streamed with `io::Write` / `io::Read`. Each transfer has an id and is
  checked end to end: a lost or out-of-order chunk, a wrong length, or a
  transfer abandoned by the sender is reported, never delivered as data.

The lanes are not ordered relative to each other: a message sent during a
1 GB transfer arrives at once instead of waiting behind it. Mention a
transfer's id in a message to link the two.

Every message and transfer carries a 16-bit **kind** that you choose, to
say what the payload is: `send_kind(kind, msg)` / `recv_kind(&mut buf)`
(`next_kind()` peeks it, to pick a handler first), `send_bulk_kind`,
`bulk_writer_kind`, and `BulkReader::kind()` before any data is read. The
plain calls send `KIND_UNSPECIFIED` (0). How you use the 16 bits is up to
you, e.g. a type in the high bits and a sequence number in the low ones.

While both sides are busy, a message or chunk costs a few atomic operations
and one copy, with no system call; blocking calls spin for a few
microseconds before sleeping, so quick replies cost none either.

```rust,no_run
use adaptif_gatotkaca_eventfd::{GkChannel, GkProcess, GkReceiver};
use std::io::{Read, Write};
use std::process::Command;

fn main() -> std::io::Result<()> {
    let (mut tx, rx) = GkChannel::new()?;

    // Hand the receiving end to a child process...
    let (mut child, mut worker) = GkProcess::spawn(&mut Command::new("./worker"))?;
    worker.send(&rx)?;
    drop(rx); // our copy now belongs to the child: dropping it doesn't close

    // ...then send messages and bulk data.
    const JOB: u16 = 1;
    const IMAGE: u16 = 2;
    tx.send_kind(JOB, b"job 1")?;
    let id = tx.send_bulk_kind(IMAGE, &vec![0u8; 200 << 20])?; // 200 MiB, any size
    tx.send(&id.to_le_bytes())?;

    // Or stream (length known or not), e.g. a file:
    let mut w = tx.bulk_writer(None)?;
    std::io::copy(&mut std::fs::File::open("data.bin")?, &mut w)?;
    w.finish()?;
    drop(w);

    drop(tx); // the worker gets BrokenPipe after the last data
    child.wait()?;
    Ok(())
}

// In ./worker:
fn worker() -> std::io::Result<()> {
    let mut rx: GkReceiver = GkProcess::from_parent()?.recv_as()?;
    let mut msg = Vec::new();
    match rx.recv_vec_kind(&mut msg)? {
        (1, _) => { /* a job: "job 1" */ }
        (kind, _) => eprintln!("unexpected kind {kind}"),
    }
    let mut data = Vec::new();
    rx.recv_bulk_vec_kind(&mut data, 1 << 30)?;     // (2, id), limit 1 GiB
    let mut file = Vec::new();
    rx.bulk_reader()?.read_to_end(&mut file)?;      // or stream it
    Ok(())
}
```

- **Sizes** (`ChannelOptions`, all configurable): message ring 1 MiB, bulk
  ring 4 MiB, messages and chunks up to 64 KiB. On Windows, where the memory
  is committed when the channel is created, the defaults are a 256 KiB
  message ring and a 1 MiB bulk ring. Transfers themselves have no size
  limit; `recv_bulk_vec` takes a limit to protect the receiver's memory.
  `huge_pages: HugePages::Prefer` (or `Require`) puts the rings on huge
  pages, as for [`GkSharedMemory`](#shared-memory-gksharedmemory).
- **Blocking / non-blocking:** `set_nonblocking(true)` makes calls fail with
  `WouldBlock`; bulk writes may then be partial, like any `io::Write`.
  `send_bulk` always blocks until the data is in the ring; likewise
  `recv_bulk_vec` fails with `WouldBlock` only before a transfer starts, then
  it waits for the rest.
- **Event loops:** a `GkReceiver` is readable (`AsFd`/`AsSocket`, mio,
  tokio's `AsyncFd` on unix) while a lane may hold data it has not seen, and
  only a call that returns `WouldBlock` clears that (see
  [Event loops](#event-loops-readiness-and-recv_batch) below); a `GkSender`
  is readable when space may have been freed. `BulkReader::pause` /
  `BulkWriter::pause` (+ `GkSender::resume_bulk`) keep a transfer open while
  you serve the other lane.
- **In place:** `reserve` / `commit` for messages, `recv_with` and
  `BulkReader::for_each_chunk` to read without copying.
- **Closing:** dropping one end makes the other side fail with `BrokenPipe`
  (the receiver after draining). A dropped unfinished `BulkWriter` abandons
  its transfer: the reader gets `ConnectionAborted`. A peer *process* that
  dies is detected by blocking calls within about a quarter second.
- **Liveness:** `peer_gone()` tells a non-blocking user (an event loop)
  that the other end was closed or its process died; `peer_pid()` names
  that process (`process_alive(pid)`, since 0.3.3, is the same check for
  any pid). A process that has exited but not been reaped yet (a
  zombie) counts as dead (since 0.3.2) on Linux, Android, macOS, iOS,
  FreeBSD and NetBSD, and always for your own children; on OpenBSD,
  DragonFly and illumos only once its parent reaps it. A peer in another
  PID namespace (Linux containers) cannot be looked up: only its closing
  is noticed, not its death. While an end is on its way to another process
  it has no owner: if that process dies before it receives the end, the
  other end is not told (watch the `GkProcess` connection, or use a
  timeout).
- **Sharing:** `GkProcess::send(&end)` / `recv_as::<GkSender>()` /
  `recv_as::<GkReceiver>()` on every OS, `send_to`/`recv_from` over a
  `UnixStream` on unix, and `fork()` (the process that keeps an end calls
  `claim()`, the other `detach()`es its copy).
- **C:** `gk_channel_new`, `gk_sender_send`, `gk_receiver_recv`,
  `gk_sender_send_bulk`, `gk_sender_bulk_begin`/`_write`/`_finish`,
  `gk_receiver_bulk_begin`/`_read`/`_end`, and `_kind` variants of the
  send, receive and begin calls, ... (see the header and
  [`examples/c/channel.c`](examples/c/channel.c)).

Rough numbers between two threads (`cargo run --release --example
channel_bench`), macOS on Apple Silicon:

| | `GkChannel` | pipe | unix socket |
|---|---|---|---|
| 64 B messages per second | ~15.2 M | ~1.2 M | ~0.9 M |
| 1 KiB messages per second | ~14.7 M | ~1.0 M | ~0.8 M |
| 1 GiB bulk transfer (one copy each side) | ~28.7 GiB/s | ~12.8 GiB/s | ~2.5 GiB/s |
| ping-pong round trip | ~0.25 µs | | ~3.6 µs |

A message sent while a 512 MiB transfer is in progress arrives in about
1 µs (99th percentile 2.6 µs). Multi-producer channels (64 B messages,
`recv_batch(256)`): ~12.9 M/s with 1 producer, ~17.3 M/s with 2, ~5.5 M/s
with 4 and ~3.6 M/s with 8 (the producers contend for one reservation
counter). A zero-copy pool hand-over (alloc, lend, take, give back) costs
~0.1–0.2 µs. Your numbers will differ; run the benchmark on your machine.

### Several producers: `GkMpSender`

`GkChannel::new_mpsc()` (or `mpsc_with_options`) gives a sender that is
`Clone + Send + Sync`: any number of threads of the owning process send
through `&self`, without a lock.

```rust
use adaptif_gatotkaca_eventfd::GkChannel;

let (tx, mut rx) = GkChannel::new_mpsc()?;
let workers: Vec<_> = (0..4u16)
    .map(|t| {
        let tx = tx.clone();
        std::thread::spawn(move || tx.send_kind(t, b"done").unwrap())
    })
    .collect();
drop(tx); // the channel closes when the last clone is dropped
for w in workers {
    w.join().unwrap();
}
let mut n = 0;
while rx.recv_batch(64, |_kind, msg| assert_eq!(msg, b"done")).is_ok() {
    n += 1;
}
assert!(n >= 1);
# Ok::<(), std::io::Error>(())
```

- **Messages** are lock-free: a sender claims its record with one CAS on a
  shared reservation counter, copies, and publishes the record by storing
  its header. Each thread's messages arrive in the order it sent them.
  `try_send` / `try_reserve` never wait (`WouldBlock` when full, after which
  the sender's descriptor becomes readable when space is freed); `send` /
  `reserve` wait unless `set_nonblocking(true)` (shared by all clones).
  `reserve` + `MpSendSlot::commit(n)` writes in place; a dropped slot sends
  nothing and doesn't hold up later messages.
- **Bulk transfers** go through `tx.bulk()`, which locks the bulk lane for
  one transfer at a time (`send_bulk`, `bulk_writer`, ...).
- **One process.** All clones belong to the owning process. Hand the end to
  another process with `GkProcess::send(&tx)` and `recv_as::<GkMpSender>()`
  there (clones left behind fail with `PermissionDenied`); after `fork`,
  `claim()` in the process that sends and `detach()` in the other. A
  multi-producer end received as a plain `GkSender` (or the reverse) is
  refused with `InvalidData` and closed, so the receiver sees `BrokenPipe`
  instead of hanging.
- **The receiver** is an ordinary `GkReceiver`.

### Event loops: readiness and `recv_batch`

A receiver's descriptor follows two rules, so a level-triggered poller
(asyncio's `add_reader`, `poll`, `epoll` without `EPOLLET`) never misses
data:

1. **It starts out waiting.** A fresh channel rings the receiver's doorbell
   on the first message, so a receiver registered before it ever called
   `recv` still wakes.
2. **Only `WouldBlock` clears it.** A loop that stops early (a budget) is
   readable again at once. When one lane returns `WouldBlock` while the
   other still holds data, the doorbell is rung again for that data.

`recv_batch(max, |kind, msg| ...)` drains up to `max` messages in place: it
waits (or returns `WouldBlock`) only for the first one, frees the space of
the whole batch at once, and wakes the sender at most once. That is the
budgeted drain an event loop wants:

```rust
use adaptif_gatotkaca_eventfd::GkChannel;

let (mut tx, mut rx) = GkChannel::new()?;
rx.set_nonblocking(true);
for i in 0..10u8 {
    tx.send(&[i])?;
}
// One "readable" callback with a budget of 4: the rest stays queued and the
// descriptor stays readable, so the loop calls back.
let n = rx.recv_batch(4, |_kind, msg| { let _ = msg[0]; })?;
assert_eq!(n, 4);
# Ok::<(), std::io::Error>(())
```

## Shared memory: `GkSharedMemory`

Plain shared memory that you can hand to other processes the same way as
an eventfd: zero-filled, rounded up to whole pages, the same API on every
OS. Sharing gives the other process a view of the same memory; both keep
using it, and it is freed when the last process drops it. `fork()` shares
it with no code.

Nothing in it is synchronised for you. Use atomics in the memory, or an
eventfd as a doorbell: data written before `efd.write()` is visible to the
process whose `efd.read()` sees that write.

```rust,no_run
use adaptif_gatotkaca_eventfd::{EfdFlags, GkEventFd, GkProcess, GkSharedMemory};
use std::process::Command;

fn main() -> std::io::Result<()> {
    let shm = GkSharedMemory::new(64 << 20)?; // 64 MiB
    let ready = GkEventFd::new(0, EfdFlags::NONE)?;
    let (mut child, mut worker) = GkProcess::spawn(&mut Command::new("./worker"))?;
    worker.send(&shm)?;
    worker.send(&ready)?;

    // SAFETY: the worker reads only after the doorbell.
    unsafe { shm.as_mut_slice()[..5].copy_from_slice(b"hello") };
    ready.write(1)?;
    child.wait()?;
    Ok(())
}

// In ./worker:
fn worker() -> std::io::Result<()> {
    let mut parent = GkProcess::from_parent()?;
    let shm: GkSharedMemory = parent.recv_as()?;
    let ready = parent.recv()?;
    ready.read()?;
    // SAFETY: the parent no longer writes these bytes.
    assert_eq!(unsafe { &shm.as_slice()[..5] }, b"hello");
    Ok(())
}
```

- **Access:** `as_ptr()` (page-aligned), `len()`, and the `unsafe`
  `as_slice()` / `as_mut_slice()`: other threads and processes can write the
  memory at any time, so Rust can't check the borrows for you.
- **Sharing:** `GkProcess::send(&shm)` / `recv_as::<GkSharedMemory>()` on
  every OS, `send_to`/`recv_from` over a `UnixStream` on unix, and `fork()`.
  `AsFd` (unix) and `AsHandle` (Windows) give the underlying object.
- **Huge pages** (`SharedMemoryOptions { huge_pages, huge_page_size,
  populate }`): `HugePages::Prefer` uses them if the system can provide them
  and falls back to normal pages; `HugePages::Require` fails instead
  (`Unsupported`, `PermissionDenied` or `OutOfMemory`). `is_huge()` and
  `page_size()` tell what you got.

  | OS | Huge pages |
  |---|---|
  | Linux | hugetlb pages, reserved beforehand (`vm.nr_hugepages`); `Prefer` without a reservation asks for transparent huge pages |
  | FreeBSD | large pages |
  | Windows | large pages; the user needs the "Lock pages in memory" right |
  | macOS, iOS, other unix | none: `Prefer` gives normal pages, `Require` fails with `Unsupported` |

  `populate: true` touches every page at creation, so later accesses don't
  fault.
- **Trust:** a process you share memory with can write anything in it, so
  check what you read. It can't resize it: on Linux, Android and FreeBSD the
  size is sealed (and unsealed objects are refused on receipt), and macOS
  and Windows don't allow it. On NetBSD, illumos, OpenBSD and DragonFly a
  peer could shrink it and crash your process on its next access; share only
  with processes you trust there. The same applies to channels.
- **C:** `gk_shm_new`, `gk_shm_new_ex` (`gk_shm_options`,
  `GK_HUGE_PAGES_*`), `gk_shm_ptr`, `gk_shm_len`, `gk_shm_page_size`,
  `gk_shm_is_huge`, `gk_shm_fd` / `gk_shm_handle`, `gk_shm_free`,
  `gk_process_send_shm`, `gk_process_recv_shm` (see
  [`examples/c/shared_memory.c`](examples/c/shared_memory.c)).

## Zero-copy buffers: `GkShmPool`

A pool of shared memory that one process allocates from and lends to
another, which reads the data in place and gives it back by dropping it.
Only a 16-byte lease travels (e.g. in a channel message):

```rust
use adaptif_gatotkaca_eventfd::{GkChannel, GkShmPool, ShmLease};

let pool = GkShmPool::new(64 << 20)?;        // allocating side
let view = pool.view();                      // borrowing side (send it to another process)
let (tx, mut rx) = GkChannel::new_mpsc()?;

let mut block = pool.alloc(5)?;
block.as_mut_slice()[..5].copy_from_slice(b"hello");
tx.send(&block.lend(5).to_bytes())?;          // 16 bytes

let mut lease = [0u8; 16];
rx.recv(&mut lease)?;
// SAFETY: the lease comes from this pool and is taken once.
let buf = unsafe { view.take(ShmLease::from_bytes(&lease)) }?;
assert_eq!(&buf[..], b"hello");               // read in place, no copy
drop(buf);                                    // gives the block back
assert_eq!(pool.stats().lent, 0);
# Ok::<(), std::io::Error>(())
```

- **One allocator, any borrowers.** Only the creating process allocates
  (from any thread; a buddy allocator over power-of-two runs of `granule`
  bytes, default 4 KiB). Its bookkeeping lives in its own memory, so a peer
  can't corrupt it. Views (`pool.view()`, `GkProcess::send(&view)` +
  `recv_as::<GkShmPoolView>()`, or `fork`) take leases.
- **Giving back** is dropping the `ShmBuf`: one CAS onto a return stack in
  the shared memory, from any thread, no lock, no system call. The
  allocator collects the stack with one swap when it next needs space.
- **Checked returns.** A lease carries the block's generation; a stale or
  duplicated return is refused (`stats().bad_returns`) instead of freeing a
  block someone else holds.
- **A dead borrower:** once you know it is gone (its channel reports
  `BrokenPipe`), `unsafe pool.reclaim_all()` takes back what it held.
- **Sizes:** `ShmPoolOptions { size, granule, huge_pages }`; default 64 MiB
  (16 MiB on Windows, where it is committed up front).
- **C:** `gk_shm_pool_new`, `gk_shm_pool_alloc`, `gk_shm_block_ptr`,
  `gk_shm_block_lend`, `gk_shm_pool_new_view`, `gk_shm_pool_view_take`,
  `gk_shm_buf_ptr`/`_len`/`_free`, `gk_shm_pool_get_stats`,
  `gk_process_send_shm_pool_view` / `gk_process_recv_shm_pool_view`; see
  [`examples/c/mpsc_pool.c`](examples/c/mpsc_pool.c).

## C usage

Build with the `ffi` feature to export a C ABI that matches
`<sys/eventfd.h>`. The header is
[`include/adaptif_gatotkaca_eventfd.h`](include/adaptif_gatotkaca_eventfd.h).
All exported symbols are prefixed with `gk_` on every platform, so they never
clash with libc:

| C function | Behavior |
|---|---|
| `int gk_eventfd(unsigned int initval, int flags)` | `eventfd(2)` |
| `int gk_eventfd_read(int fd, eventfd_t *value)` | `eventfd_read(3)` |
| `int gk_eventfd_write(int fd, eventfd_t value)` | `eventfd_write(3)` |
| `int gk_eventfd_close(int fd)` | `close(2)` of an eventfd |
| `intptr_t gk_eventfd_read_buf(int fd, void *buf, size_t count)` | `read(2)` of an eventfd: 8 or -1 (`EINVAL` if `count < 8`) |
| `intptr_t gk_eventfd_write_buf(int fd, const void *buf, size_t count)` | `write(2)` of an eventfd: 8 or -1 |
| `ssize_t gk_read(int fd, void *buf, size_t count)` | `read(2)` of *any* fd: eventfd semantics for ours, else the real `read` (`int`/`_read` on Windows) |
| `ssize_t gk_write(int fd, const void *buf, size_t count)` | `write(2)` of any fd (`int`/`_write` on Windows) |
| `int gk_close(int fd)` | `close(2)` of any fd (`_close` on Windows) |
| `int gk_dup(int fd)` | `dup(2)` of any fd: a new descriptor on the same counter for ours, else the real `dup` (`_dup` on Windows) |
| `int gk_dup2(int oldfd, int newfd)` | `dup2(2)` of any fd (`_dup2` on Windows: returns 0, and `newfd` must be `>= 65536` for eventfds) |
| `int gk_dup3(int oldfd, int newfd, int flags)` | Unix only: `dup3(2)` of any fd, `flags` is `0` or `O_CLOEXEC` (emulated on macOS) |
| `uintptr_t gk_eventfd_socket(int fd)` | Windows only: the `SOCKET` to `WSAPoll`/`select` on |

They follow C conventions: `-1` and `errno` on failure. Flags are
`GK_EFD_SEMAPHORE`, `GK_EFD_NONBLOCK` and `GK_EFD_CLOEXEC`.

The header computes `GK_EVENTFD_NATIVE` in one place: 1 on Linux, Android,
FreeBSD 13+, NetBSD 10+ and illumos, where it includes the system
`<sys/eventfd.h>` (so `EFD_*` have the OS's own values) and the `gk_`
functions pass straight through to libc (`gk_eventfd_write_buf` writes 8
bytes of a longer buffer). Elsewhere (macOS, iOS, OpenBSD,
DragonFly, Windows) it also defines the standard names `eventfd`,
`eventfd_read`, `eventfd_write` (as `static inline` wrappers), `eventfd_t`
and `EFD_*`, unless you define `GK_EVENTFD_NO_COMPAT_NAMES`.

```c
#include <stdio.h>
#include "adaptif_gatotkaca_eventfd.h"

int main(void) {
    int fd = gk_eventfd(0, GK_EFD_NONBLOCK);
    if (fd < 0) { perror("eventfd"); return 1; }

    gk_eventfd_write(fd, 3);
    gk_eventfd_write(fd, 4);

    eventfd_t value = 0;
    if (gk_eventfd_read(fd, &value) != 0) { perror("eventfd_read"); return 1; }
    printf("value = %llu\n", (unsigned long long)value); /* 7 */

    gk_eventfd_close(fd); /* not close(): see Limitations */
    return 0;
}
```

To poll: on unix, `poll`/`select`/`kqueue` the returned fd itself (it is
readable iff the counter is non-zero). On Windows the fd is a synthetic
number (>= 65536, never a CRT fd); `WSAPoll`/`select` the socket from
`gk_eventfd_socket(fd)` and call `WSAStartup` yourself before using Winsock.

### Unchanged Linux code: `GK_EVENTFD_WRAP_IO`

Code that does raw `read(efd, &v, 8)` / `write(efd, &v, 8)` / `close(efd)` /
`dup(efd)` can be compiled unchanged on the shim platforms by defining
`GK_EVENTFD_WRAP_IO` before including the header. It then redirects
`read`/`write`/`close`/`dup`/`dup2` (plus `dup3` on unix, and on Windows also
`_read`/`_write`/`_close`/`_dup`/`_dup2`) to the matching `gk_*` functions, which give our eventfds eventfd semantics
and forward every other descriptor to the real function. It is a no-op where
`GK_EVENTFD_NATIVE` is 1. The redirects are function-like macros, so they only
affect calls in code compiled with this header (not prebuilt libraries, not
Rust), don't affect `&read` or function pointers, and do rewrite member calls
such as `obj->read(a, b, c)` (`#undef` them in such files). See
[`examples/c/wrap_io.c`](examples/c/wrap_io.c).

### Building

```sh
# Build the static library and print the system libraries it needs:
cargo rustc --release --features ffi --crate-type staticlib -- --print native-static-libs

# Linux / macOS (use the libraries printed above)
cc -std=c11 -Iinclude main.c target/release/libadaptif_gatotkaca_eventfd.a -lpthread -lm -ldl -o main

# Windows (MSVC developer prompt)
cl /MD /Iinclude main.c target\release\adaptif_gatotkaca_eventfd.lib ws2_32.lib userenv.lib ntdll.lib bcrypt.lib advapi32.lib kernel32.lib
```

On Windows, link the C program against the same dynamic CRT as Rust (`/MD`)
so both sides see the same `errno`.

[`examples/c/smoke.c`](examples/c/smoke.c),
[`examples/c/wrap_io.c`](examples/c/wrap_io.c) and
[`examples/c/process.c`](examples/c/process.c) (a parent and a spawned
child sharing an eventfd through the process API),
[`examples/c/channel.c`](examples/c/channel.c) and
[`examples/c/shared_memory.c`](examples/c/shared_memory.c) are fuller
examples. They
build warning-free with `-std=c11 -Wall -Wextra -Werror` (gcc, clang) and
`/W3 /WX` (MSVC), and exit 0 when every check passes.

From Rust, the same functions are available without the `ffi` feature in
`adaptif_gatotkaca_eventfd::compat`: `eventfd`, `eventfd_read`,
`eventfd_write`, `eventfd_close`, `eventfd_read_buf`, `eventfd_write_buf`,
`eventfd_dup`, `eventfd_dup2`, `eventfd_dup3` (unix) and (Windows)
`eventfd_socket`.

## Feature flags

| Feature | Default | Effect |
|---|---|---|
| `mio` | off | `impl mio::event::Source for GkEventFd` |
| `ffi` | off | Export the C ABI (`gk_eventfd*`), matching `include/adaptif_gatotkaca_eventfd.h` |
| `force-shim` | off | Use the portable Unix shim even where a native eventfd exists. Meant for differential testing against the kernel, not production. Has no effect on other platforms. |

## Semantics

These match Linux `eventfd(2)` on every backend:

| Operation | Behavior |
|---|---|
| `write(n)` | Adds `n` to the counter |
| `write(u64::MAX)` | Fails with `EINVAL` (`ErrorKind::InvalidInput`) |
| `write` that would push the counter past `EFD_MAX` (`u64::MAX - 1`) | Blocks until a read makes room, or `EAGAIN` (`WouldBlock`) if non-blocking |
| `read()`, normal mode | Returns the counter and resets it to 0 |
| `read()`, `EFD_SEMAPHORE` | Returns 1 and decrements the counter |
| `read()` when the counter is 0 | Blocks, or `EAGAIN` (`WouldBlock`) if non-blocking |
| `io::Read` / `io::Write` with a buffer under 8 bytes | Fails with `EINVAL` (`InvalidInput`) |
| Readiness | Readable iff counter > 0 |

On the native platforms (Linux, Android, FreeBSD 13+, NetBSD 10+ and illumos) the flag values come
from `libc`, so they always match that kernel's ABI (FreeBSD's `EFD_NONBLOCK`
is `0x4`, for example). Always use the `EFD_*` constants or `EfdFlags`, never
hard-coded numbers. On the shim platforms they use the Linux x86/arm values:
`EFD_SEMAPHORE = 1`, `EFD_NONBLOCK = 0o4000`, `EFD_CLOEXEC = 0o2000000`. On
Windows the sockets are always non-inheritable, with or without `EFD_CLOEXEC`. The counter type is
`eventfd_t = u64`.

## Limitations

None of these apply on Linux, Android, FreeBSD 13+, NetBSD 10+ and illumos, where the descriptor is
the kernel eventfd. They apply to the shim backends (macOS, iOS, OpenBSD,
DragonFly, Windows, and any platform built with `force-shim`):

- **Raw I/O has no eventfd semantics.** `read(2)`, `write(2)` or `recv` on
  the shim descriptor reach the internal signalling pipe or socket, not the
  counter. Use `GkEventFd::read`/`write`, the `compat` functions, or in C
  `gk_read`/`gk_write` (or `GK_EVENTFD_WRAP_IO`).
- **Close with `eventfd_close`.** A descriptor obtained from
  `compat::eventfd` (or `gk_eventfd` in C) is registered with the compat
  layer. Close it with `eventfd_close` (or `gk_close`), not a raw
  `close`/`closesocket`. (On unix the registry notices a number that was
  closed behind its back and reused, and forgets it without closing anything.)
- **Sharing is explicit after `exec()`.** `fork()` shares the counter
  automatically. A spawned or `exec`'d child, or an unrelated process, gets
  it through `export_inheritable`/`import`, `send_to`/`recv_from` or (Windows)
  `export_to`/`import`, see "Sharing with other processes". Plain fd
  inheritance without a token works only on the native platforms, where the
  descriptor is the kernel eventfd.
- **Not async-signal-safe.** Operations take a short cross-process lock, so
  calling into an eventfd from a signal handler that interrupted an
  operation on the same eventfd deadlocks. (A process that dies holding the
  lock is detected and the lock is taken over, also while it is an
  unreaped zombie: since 0.3.2, except on OpenBSD and DragonFly, where it
  must be reaped first.)
- **No write readiness.** `POLLOUT` and writability are not reported in a
  meaningful way. Only readability (counter > 0) is supported.
- **Duplicate through the crate.** Use `GkEventFd::try_clone` in Rust and
  `eventfd_dup`/`eventfd_dup2`/`eventfd_dup3` (C: `gk_dup*`, or plain
  `dup`/`dup2`/`dup3` under `GK_EVENTFD_WRAP_IO`). On macOS/BSD a raw
  `dup()`/`fcntl(F_DUPFD)` copy also works: it is recognised by its pipe the
  first time it is passed to the crate. But the eventfd ends when every
  descriptor the crate knows about is closed, so a raw copy that was never
  passed to the crate stops working once the original is closed.
- **Windows descriptors are synthetic.** `gk_dup` returns another synthetic
  number (`>= 65536`); `gk_dup2` onto a CRT descriptor number fails with
  `EBADF`. The CRT's own `_dup` cannot copy them (use `gk_dup`).

## MSRV

The minimum supported Rust version is **1.85** (edition 2024). Raising the MSRV counts as a minor version bump.

## About

`adaptif-gatotkaca-eventfd` is developed and maintained by
[PT Adaptif Sinergi Dinamis](https://adaptif.co.id/). Source code, issues and
contributions: <https://github.com/csatrio/adaptif-gatotkaca-eventfd>.

## License

Licensed under either of

- Apache License, Version 2.0 ([LICENSE-APACHE](LICENSE-APACHE) or <https://www.apache.org/licenses/LICENSE-2.0>)
- MIT license ([LICENSE-MIT](LICENSE-MIT) or <https://opensource.org/licenses/MIT>)

at your option.

Unless you explicitly state otherwise, any contribution intentionally submitted
for inclusion in this work by you, as defined in the Apache-2.0 license, shall
be dual licensed as above, without any additional terms or conditions.

Copyright © 2026 [PT Adaptif Sinergi Dinamis](https://adaptif.co.id/).
