//! These tests invoke the public one-use boundary in fresh child processes.
//! The ordinary unit process never consumes or resets the SDK permit.
use super::*;
use std::{
    io::Read,
    process::{Command, Stdio},
    sync::mpsc,
    thread,
};

fn descriptor() -> GuestDescriptor {
    let mut limits = json!({});
    for (name, value) in context::LIMITS {
        limits[name] = value.into();
    }
    limits["scopes"] = 1.into();
    limits["live_handles"] = 32.into();
    GuestDescriptor::new(
        json!({"release_id":"a".repeat(64),"deployment_sha256":"b".repeat(64),
        "codec_version":3,"guest_protocol":4,"allowed_access_profiles":["contract_bound"],
        "capabilities":{"copied":true,"serial":true,"scoped_buffer":true},"supported_limits":limits,
        "configured_hard_ms":8000,"session_principal_policy_ref":"fixture"}),
    )
    .unwrap()
}
fn config() -> TransportConfig {
    TransportConfig::managed(
        "fixture".into(),
        json!({"kind":"local_host","subject":"application",
        "tenant":null,"delegation_id":null}),
    )
    .unwrap()
}
struct NeverConstructed;
impl Handler for NeverConstructed {
    fn invoke(&mut self, _: &Value, _: &[u8], _: u64) -> HandlerResult<(Value, Vec<u8>)> {
        panic!("unexpected foreign entry")
    }
    fn commit(&mut self) {
        panic!("unexpected commit")
    }
    fn abort(&mut self) -> CleanupResult {
        panic!("unexpected abort")
    }
    fn close(&mut self) -> CleanupResult {
        panic!("unexpected close")
    }
}
fn first_failure() {
    let mut invalid = config();
    invalid.readiness_ms = 0;
    let result = serve(
        descriptor(),
        invalid,
        |_| -> HandlerResult<NeverConstructed> { panic!("factory before valid configuration") },
    );
    assert_eq!(result.reason, TerminationReason::InitializationFailed);
    assert_eq!(result.cleanup, CleanupResult::Complete);
}
fn repeated() {
    first_failure();
    let result = serve(
        descriptor(),
        config(),
        |_| -> HandlerResult<NeverConstructed> { panic!("second factory entry") },
    );
    assert_eq!(result.reason, TerminationReason::InitializationFailed);
    assert_eq!(result.cleanup, CleanupResult::Complete);
}

#[cfg(target_os = "linux")]
fn fork_with_inherited_lock() {
    use std::os::fd::FromRawFd;
    first_failure();
    let (entered_tx, entered_rx) = mpsc::sync_channel(1);
    let (release_tx, release_rx) = mpsc::sync_channel(1);
    let holder = thread::spawn(move || {
        let _held = CLEANUP.lock().unwrap();
        entered_tx.send(()).unwrap();
        release_rx.recv_timeout(Duration::from_secs(10)).unwrap();
    });
    entered_rx.recv_timeout(Duration::from_secs(2)).unwrap();
    let descriptor = descriptor();
    let transport = config();
    let mut pipe = [-1; 2];
    // SAFETY: private fixture pipe, one owned end in each process. The child
    // performs the public PID-first refusal and one byte write, then _exit.
    assert_eq!(
        unsafe { libc::pipe2(pipe.as_mut_ptr(), libc::O_CLOEXEC) },
        0
    );
    let child = unsafe { libc::fork() };
    assert!(child >= 0);
    if child == 0 {
        unsafe {
            libc::close(pipe[0]);
        }
        let result = serve(
            descriptor,
            transport,
            |_| -> HandlerResult<NeverConstructed> { panic!("inherited factory entry") },
        );
        let passed = result.reason == TerminationReason::InitializationFailed
            && result.cleanup == CleanupResult::Unresolved(CleanupReason::CleanupUnknown);
        let marker = if passed { b'Y' } else { b'N' };
        unsafe {
            let _ = libc::write(pipe[1], (&marker as *const u8).cast(), 1);
            libc::_exit(if passed { 0 } else { 1 });
        }
    }
    unsafe {
        libc::close(pipe[1]);
    }
    let read = unsafe { std::fs::File::from_raw_fd(pipe[0]) };
    let end = Instant::now() + Duration::from_secs(2);
    let mut io = deadline_io::Pipe::new(read, None, end).unwrap();
    let mut marker = [0];
    let receipt = read_exact(&mut io, &mut marker, end);
    if receipt.is_err() {
        unsafe {
            let _ = libc::kill(child, libc::SIGKILL);
        }
    }
    let mut status = 0;
    assert_eq!(unsafe { libc::waitpid(child, &mut status, 0) }, child);
    release_tx.send(()).unwrap();
    holder.join().unwrap();
    io.retire(end).unwrap();
    receipt.unwrap();
    assert_eq!(marker, [b'Y']);
    assert!(libc::WIFEXITED(status));
    assert_eq!(libc::WEXITSTATUS(status), 0);
}

#[test]
fn process_owned_permit_checks_pid_before_inherited_lock() {
    const SELECTOR: &str = "SNAKEPIT_PRIVATE_GUARD_TEST";
    if let Ok(case) = std::env::var(SELECTOR) {
        match case.as_str() {
            "repeat" => repeated(),
            #[cfg(target_os = "linux")]
            "fork-locked" => fork_with_inherited_lock(),
            _ => panic!("invalid private child fixture selector"),
        }
        return;
    }
    #[cfg(target_os = "linux")]
    let cases = ["repeat", "fork-locked"];
    #[cfg(not(target_os = "linux"))]
    let cases = ["repeat"];
    for case in cases {
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "guard_tests::process_owned_permit_checks_pid_before_inherited_lock",
                "--nocapture",
            ])
            .env(SELECTOR, case)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .unwrap();
        let mut output = child.stdout.take().unwrap();
        let (tx, rx) = mpsc::sync_channel(1);
        let reader = thread::spawn(move || {
            let mut bytes = Vec::new();
            let result = output.by_ref().take(65_537).read_to_end(&mut bytes);
            let _ = tx.send((result, bytes));
        });
        let observed = rx.recv_timeout(Duration::from_secs(15));
        if observed.is_err() {
            let _ = child.kill();
        }
        let status = child.wait().unwrap();
        reader.join().unwrap();
        let (result, bytes) = observed.expect("child did not retire within its fixture deadline");
        result.unwrap();
        assert!(bytes.len() <= 65_536);
        assert!(status.success(), "guard child {case} failed");
    }
}
