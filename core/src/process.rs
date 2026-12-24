//! Runs a program that the user can stop while it works.

use std::{
    io::{self, Read, Write},
    process::{Command, Output, Stdio},
    sync::atomic::{AtomicBool, Ordering},
    thread,
    time::{Duration, Instant},
};

use crate::CoreError;

/// The app's Cancel button for one review or pull request.
#[derive(Default, uniffi::Object)]
pub struct StopSignal(AtomicBool);

#[uniffi::export]
impl StopSignal {
    #[uniffi::constructor]
    pub fn new() -> Self {
        Self::default()
    }

    pub fn stop(&self) {
        self.0.store(true, Ordering::Relaxed);
    }

    pub fn stopped(&self) -> bool {
        self.0.load(Ordering::Relaxed)
    }
}

impl StopSignal {
    pub(crate) fn check(&self) -> Result<(), CoreError> {
        if self.stopped() { Err(stopped()) } else { Ok(()) }
    }
}

const STOPPED: &str = "stopped";

pub(crate) fn stopped() -> CoreError {
    CoreError::coded(STOPPED, &[], "Stopped")
}

pub(crate) fn is_stopped(e: &CoreError) -> bool {
    matches!(e, CoreError::Coded { code, .. } if code == STOPPED)
}

pub(crate) enum Ended {
    Done(Output),
    TimedOut,
    Stopped,
}

/// Runs `cmd` to its end, or ends it with everything it started: git leaves the network to a child.
pub(crate) fn run(cmd: &mut Command, stdin: &str, timeout: Option<Duration>, stop: &StopSignal) -> io::Result<Ended> {
    if stop.stopped() {
        return Ok(Ended::Stopped);
    }
    #[cfg(unix)]
    std::os::unix::process::CommandExt::process_group(cmd, 0);
    #[cfg(unix)]
    unblock_signals(cmd);
    let mut child = cmd.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn()?;

    let (mut pipe, input) = (child.stdin.take().unwrap(), stdin.to_string());
    // It may stop without reading; what it says then matters more than the closed pipe.
    let writer = thread::spawn(move || drop(pipe.write_all(input.as_bytes())));
    let reader = |mut pipe: Box<dyn Read + Send>| {
        thread::spawn(move || {
            let mut all = Vec::new();
            let _ = pipe.read_to_end(&mut all);
            all
        })
    };
    let stdout = reader(Box::new(child.stdout.take().unwrap()));
    let stderr = reader(Box::new(child.stderr.take().unwrap()));

    let start = Instant::now();
    loop {
        if let Some(status) = child.try_wait()? {
            let _ = writer.join();
            return Ok(Ended::Done(Output { status, stdout: stdout.join().unwrap_or_default(), stderr: stderr.join().unwrap_or_default() }));
        }
        let late = timeout.is_some_and(|t| start.elapsed() > t);
        if late || stop.stopped() {
            end(&mut child)?;
            return Ok(if late { Ended::TimedOut } else { Ended::Stopped });
        }
        thread::sleep(Duration::from_millis(20));
    }
}

/// The app's threads may have every signal blocked, a program inherits that, and would never hear `end` ask.
#[cfg(unix)]
fn unblock_signals(cmd: &mut Command) {
    let unblock = || {
        // SAFETY: only async-signal-safe calls, on a set of its own.
        let result = unsafe {
            let mut none = std::mem::zeroed();
            libc::sigemptyset(&mut none);
            libc::pthread_sigmask(libc::SIG_SETMASK, &none, std::ptr::null_mut())
        };
        if result == 0 { Ok(()) } else { Err(io::Error::from_raw_os_error(result)) }
    };
    // SAFETY: the closure allocates nothing and takes no lock.
    unsafe { std::os::unix::process::CommandExt::pre_exec(cmd, unblock) };
}

/// Asks first, so that git removes its lock files, then kills.
fn end(child: &mut std::process::Child) -> io::Result<()> {
    let group = format!("-{}", child.id());
    let signal = |name: &str| drop(Command::new("kill").args([name, "--", &group]).stderr(Stdio::null()).status());
    signal("-TERM");
    let start = Instant::now();
    while child.try_wait()?.is_none() {
        if start.elapsed() > Duration::from_secs(2) {
            signal("-KILL");
            let _ = child.kill();
            child.wait()?;
        }
        thread::sleep(Duration::from_millis(20));
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::sync::Arc;

    #[test]
    fn stopping_ends_what_it_started_too() {
        let mark = std::env::temp_dir().join(format!("otto-stop-{}", std::process::id()));
        let _ = std::fs::remove_file(&mark);
        let stop = Arc::new(StopSignal::new());
        let later = stop.clone();
        thread::spawn(move || {
            thread::sleep(Duration::from_millis(200));
            later.stop();
        });
        let start = Instant::now();
        let mut cmd = Command::new("sh");
        cmd.args(["-c", "(sleep 1; touch \"$0\") & wait"]).arg(&mark);
        assert!(matches!(run(&mut cmd, "", None, &stop).unwrap(), Ended::Stopped));
        assert!(start.elapsed() < Duration::from_millis(900));
        thread::sleep(Duration::from_millis(1200));
        assert!(!mark.exists());
    }

    /// The app runs the core on threads that have every signal blocked, and a child inherits that.
    #[test]
    fn a_blocked_signal_still_reaches_the_program() {
        thread::spawn(|| {
            unsafe {
                let mut all = std::mem::zeroed();
                libc::sigfillset(&mut all);
                libc::pthread_sigmask(libc::SIG_SETMASK, &all, std::ptr::null_mut());
            }
            let start = Instant::now();
            let mut cmd = Command::new("sleep");
            let ended = run(cmd.arg("5"), "", Some(Duration::from_millis(100)), &StopSignal::new()).unwrap();
            assert!(matches!(ended, Ended::TimedOut));
            assert!(start.elapsed() < Duration::from_millis(1500), "{:?}", start.elapsed());
        })
        .join()
        .unwrap();
    }

    #[test]
    fn output_input_and_time() {
        let stop = StopSignal::new();
        let Ended::Done(out) = run(&mut Command::new("cat"), "hello", None, &stop).unwrap() else { panic!() };
        assert_eq!(out.stdout, b"hello");
        let mut slow = Command::new("sleep");
        assert!(matches!(run(slow.arg("5"), "", Some(Duration::from_millis(50)), &stop).unwrap(), Ended::TimedOut));
        stop.stop();
        assert!(matches!(run(&mut Command::new("cat"), "", None, &stop).unwrap(), Ended::Stopped));
    }
}
