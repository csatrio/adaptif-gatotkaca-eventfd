//! A channel shared with a process in another PID namespace (Linux
//! containers): the pids each end records mean different processes on the
//! two sides, so neither side may infer the other's death from them.
//!
//! The test re-runs this test binary as the child, inside
//! `unshare -Urpf --mount-proc` (new user and PID namespaces), filtered to
//! `child_entry`, with `GK_CHILD_ROLE` naming what the child should do. The
//! child exits non-zero if a check fails. Skipped where user namespaces are
//! not available.

#![cfg(target_os = "linux")]

use std::io::Write as _;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use adaptif_gatotkaca_eventfd::{GkChannel, GkProcess, GkReceiver};

/// The child's bound: it exits with this code if it is still running after
/// `CHILD_LIMIT` (a regression would leave its blocking `recv` blocked).
const CHILD_TIMEOUT_EXIT: i32 = 3;
const CHILD_LIMIT: Duration = Duration::from_secs(20);

/// Prints `--OK-- <test>` when the test reached `pass()`, `--KO-- <test>`
/// otherwise (a panic, an early return or a forgotten `pass()`).
struct Case {
    name: String,
    passed: bool,
}

impl Case {
    fn start() -> Self {
        Self { name: thread::current().name().unwrap_or("unnamed").to_owned(), passed: false }
    }

    fn pass(mut self) {
        self.passed = true;
    }
}

impl Drop for Case {
    fn drop(&mut self) {
        let mark = if self.passed { "--OK--" } else { "--KO--" };
        let _ = std::io::stderr().write_all(format!("{mark} {}\n", self.name).as_bytes());
    }
}

/// The child side. Does nothing unless spawned by the test below.
#[test]
fn child_entry() {
    let Ok(role) = std::env::var("GK_CHILD_ROLE") else {
        return;
    };
    thread::spawn(|| {
        thread::sleep(CHILD_LIMIT);
        let _ = std::io::stderr().write_all(b"child: timed out\n");
        std::process::exit(CHILD_TIMEOUT_EXIT);
    });
    let code = match role.as_str() {
        "pidns_receiver" => match pidns_receiver() {
            Ok(()) => 0,
            Err(e) => {
                let _ = std::io::stderr().write_all(format!("child: {e}\n").as_bytes());
                1
            }
        },
        other => {
            let _ = std::io::stderr().write_all(format!("child: unknown role {other}\n").as_bytes());
            2
        }
    };
    std::process::exit(code);
}

/// Receives the receiver and waits (blocking, across several liveness
/// periods) for the parent's message.
fn pidns_receiver() -> std::io::Result<()> {
    let mut rx: GkReceiver = GkProcess::from_parent()?.recv_as()?;
    let mut buf = [0u8; 16];
    let n = rx.recv(&mut buf)?;
    if &buf[..n] != b"late" {
        return Err(std::io::Error::other(format!("got {:?}, want \"late\"", &buf[..n])));
    }
    Ok(())
}

/// True if `unshare -Urpf --mount-proc true` works here.
fn user_namespaces_available() -> bool {
    Command::new("unshare")
        .args(["-Urpf", "--mount-proc", "true"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

/// Guards F5: the receiver, in a child PID namespace, must not take the
/// live sender for dead (it used to fail with `BrokenPipe` after about
/// 250 ms), and the sender must not take the receiver for dead either.
#[test]
fn channel_survives_a_pid_namespace_boundary() {
    let case = Case::start();
    if !user_namespaces_available() {
        eprintln!("skipped: user namespaces are not available");
        case.pass();
        return;
    }
    let (mut tx, rx) = GkChannel::new().unwrap();
    let mut cmd = Command::new("unshare");
    cmd.args(["-Urpf", "--mount-proc"])
        .arg(std::env::current_exe().unwrap())
        .args(["--exact", "child_entry", "--nocapture", "--test-threads=1"])
        .env("GK_CHILD_ROLE", "pidns_receiver");
    let (mut child, mut peer) = GkProcess::spawn(&mut cmd).unwrap();
    peer.send(&rx).unwrap();
    drop(rx);
    // More than two liveness periods: the child's blocking recv has looked
    // at our pid several times by now.
    thread::sleep(Duration::from_millis(700));
    assert!(!tx.peer_gone(), "the receiver in the child namespace was reported gone");
    tx.send(b"late").unwrap();
    let deadline = Instant::now() + CHILD_LIMIT + Duration::from_secs(5);
    let status = loop {
        if let Some(status) = child.try_wait().unwrap() {
            break status;
        }
        if Instant::now() > deadline {
            let _ = child.kill();
            let _ = child.wait();
            panic!("child timed out");
        }
        thread::sleep(Duration::from_millis(5));
    };
    assert!(status.success(), "child failed: {status}");
    drop(tx);
    case.pass();
}
