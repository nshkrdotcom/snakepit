//! Exercise the disposable helper and real local transport, without a TCP listener.
use futures_util::FutureExt;
use std::{io, process::Stdio, time::Duration};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    process::{Child, Command},
    time::timeout,
};

const FRAME: usize = 8 * 1024 * 1024;
const LIMIT: usize = FRAME + 4;

#[derive(Clone, Copy, Debug)]
enum History {
    Roundtrip(usize),
    WrongPid,
    WrongProof,
    Oversize,
    PartialController,
    PartialPeer,
    StalledPeer,
    StalledController,
    StopBeforeBind,
    StopDuringReply,
    StopDuringOutput,
    StopBeforePrep,
    StopDuringProof,
    StopDuringWrite,
    StopAfterCompletion,
    PreexpiredSend,
    DeadlineDuringWrite,
    ReplyTooLarge(usize),
    RequestTooLarge(usize),
}

fn require(value: bool) -> io::Result<()> {
    if value {
        Ok(())
    } else {
        Err(io::ErrorKind::InvalidData.into())
    }
}

async fn packet(input: &mut (impl AsyncRead + Unpin)) -> io::Result<Vec<u8>> {
    let size = input.read_u32().await? as usize;
    require((1..=LIMIT).contains(&size))?;
    let mut bytes = vec![0; size];
    input.read_exact(&mut bytes).await?;
    Ok(bytes)
}

async fn send(output: &mut (impl AsyncWrite + Unpin), bytes: &[u8]) -> io::Result<()> {
    output.write_u32(bytes.len() as u32).await?;
    output.write_all(bytes).await?;
    output.flush().await
}

fn frame(size: usize) -> Vec<u8> {
    let mut bytes = vec![0; size + 4];
    bytes[..4].copy_from_slice(&(size as u32).to_be_bytes());
    bytes
}

#[cfg(target_os = "linux")]
fn connect(name: &str) -> io::Result<impl AsyncRead + AsyncWrite + Unpin> {
    use std::os::{
        linux::net::SocketAddrExt,
        unix::net::{SocketAddr, UnixStream},
    };
    let peer = UnixStream::connect_addr(&SocketAddr::from_abstract_name(name)?)?;
    peer.set_nonblocking(true)?;
    tokio::net::UnixStream::from_std(peer)
}

#[cfg(windows)]
fn connect(name: &str) -> io::Result<impl AsyncRead + AsyncWrite + Unpin> {
    tokio::net::windows::named_pipe::ClientOptions::new().open(format!(r"\\.\pipe\{name}"))
}

async fn closed(peer: &mut (impl AsyncRead + Unpin)) -> io::Result<()> {
    match peer.read(&mut [0]).await {
        Ok(0) => Ok(()),
        #[cfg(windows)]
        Err(e) if matches!(e.raw_os_error(), Some(109 | 232 | 233)) => Ok(()),
        #[cfg(target_os = "linux")]
        Err(e)
            if matches!(
                e.kind(),
                io::ErrorKind::BrokenPipe | io::ErrorKind::ConnectionReset
            ) =>
        {
            Ok(())
        }
        Err(e) => Err(e),
        Ok(_) => Err(io::ErrorKind::InvalidData.into()),
    }
}

async fn drained_closed(peer: &mut (impl AsyncRead + Unpin)) -> io::Result<()> {
    // A cancelled write may already have delivered a prefix. Its original
    // process must exit, and those bounded bytes do not become a second frame.
    let mut total = 0;
    let mut buffer = [0; 8192];
    loop {
        match peer.read(&mut buffer).await {
            Ok(0) => return Ok(()),
            Ok(n) => {
                total += n;
                require(total <= LIMIT)?;
            }
            #[cfg(windows)]
            Err(e) if matches!(e.raw_os_error(), Some(109 | 232 | 233)) => return Ok(()),
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::BrokenPipe | io::ErrorKind::ConnectionReset
                ) =>
            {
                return Ok(());
            }
            Err(e) => return Err(e),
        }
    }
}

async fn exercise(child: &mut Child, case: History) -> io::Result<()> {
    let mut input = child.stdin.take().unwrap();
    let mut output = child.stdout.take().unwrap();
    if matches!(case, History::StopBeforePrep) {
        send(&mut input, b"STOP").await?;
        require(child.wait().await?.success())?;
        return Ok(());
    }
    match case {
        History::Oversize | History::PartialController => {
            let prefix = ((LIMIT + 13) as u32).to_be_bytes();
            if matches!(case, History::Oversize) {
                // The controller stays open: reject before reading the body.
                input.write_all(&prefix).await?;
                child.wait().await?;
            } else {
                input.write_all(&prefix[..2]).await?;
                drop(input);
                child.wait().await?;
            }
            return Ok(());
        }
        _ => {}
    }

    let mut boot = [0; 80];
    getrandom::fill(&mut boot).expect("test bootstrap entropy");
    let pid = std::process::id();
    let expected = if matches!(case, History::WrongPid) {
        if pid == 1 { 2 } else { 1 }
    } else {
        pid
    };
    let mut setup = b"PREP".to_vec();
    setup.extend_from_slice(&10000u32.to_be_bytes());
    setup.extend_from_slice(&boot);
    send(&mut input, &setup).await?;
    require(packet(&mut output).await? == b"bound")?;
    if matches!(case, History::StopBeforeBind) {
        send(&mut input, b"STOP").await?;
        require(child.wait().await?.success())?;
        return Ok(());
    }
    let name = format!(
        "snakepit-{:032x}",
        u128::from_be_bytes(boot[..16].try_into().unwrap())
    );
    let mut binding = b"BIND".to_vec();
    binding.extend_from_slice(&expected.to_be_bytes());
    send(&mut input, &binding).await?;
    let mut peer = connect(&name)?;
    if matches!(case, History::StopDuringProof) {
        // The native accept has a real connected peer, held before proof.
        send(&mut input, b"STOP").await?;
        require(child.wait().await?.success())?;
        closed(&mut peer).await?;
        return Ok(());
    }
    if matches!(case, History::WrongPid | History::WrongProof) {
        if matches!(case, History::WrongProof) {
            let mut wrong = boot[16..48].to_vec();
            wrong[0] ^= 1;
            peer.write_all(&wrong).await?;
        }
        closed(&mut peer).await?;
        require(!child.wait().await?.success())?;
        return Ok(());
    }
    peer.write_all(&boot[16..48]).await?;
    let mut proof = [0; 32];
    peer.read_exact(&mut proof).await?;
    require(proof == boot[48..])?;
    require(packet(&mut output).await? == b"connected")?;

    if matches!(
        case,
        History::StopDuringWrite | History::DeadlineDuringWrite | History::PreexpiredSend
    ) {
        let budget = match case {
            History::PreexpiredSend => 0u32,
            History::DeadlineDuringWrite => 20,
            _ => 5000,
        };
        let mut command = b"SEND".to_vec();
        command.extend_from_slice(&budget.to_be_bytes());
        command.extend_from_slice(&(FRAME as u32).to_be_bytes());
        command.extend_from_slice(&frame(FRAME));
        send(&mut input, &command).await?;
        if matches!(case, History::StopDuringWrite) {
            let mut entered = [0];
            peer.read_exact(&mut entered).await?;
            require(entered == [0])?;
            // One original byte proves entry; the remaining 8 MiB are held.
            send(&mut input, b"STOP").await?;
        }
        let status = child.wait().await?;
        require(status.success() == matches!(case, History::StopDuringWrite))?;
        if matches!(case, History::PreexpiredSend) {
            closed(&mut peer).await?;
        } else {
            drained_closed(&mut peer).await?;
        }
        return Ok(());
    }

    let maximum = match case {
        History::ReplyTooLarge(limit) | History::RequestTooLarge(limit) => limit,
        _ => FRAME,
    };
    let data = frame(match case {
        History::Roundtrip(size) => size,
        History::RequestTooLarge(limit) => limit + 1,
        _ => 5,
    });
    let mut command = b"SEND".to_vec();
    command.extend_from_slice(&5000u32.to_be_bytes());
    command.extend_from_slice(&(maximum as u32).to_be_bytes());
    command.extend_from_slice(&data);
    send(&mut input, &command).await?;
    if matches!(case, History::RequestTooLarge(_)) {
        require(!child.wait().await?.success())?;
        closed(&mut peer).await?;
        return Ok(());
    }
    let mut received = vec![0; data.len()];
    peer.read_exact(&mut received).await?;
    require(received == data)?;
    if matches!(case, History::ReplyTooLarge(_)) {
        // Only the outer prefix is supplied. The body and controller EOF stay
        // held until the exact native helper has rejected and actually exited.
        peer.write_u32((maximum + 1) as u32).await?;
        require(!child.wait().await?.success())?;
        closed(&mut peer).await?;
        return Ok(());
    }
    match case {
        History::Roundtrip(_) | History::StopAfterCompletion => {
            peer.write_all(&data).await?;
            require(packet(&mut output).await? == data)?;
        }
        History::PartialPeer | History::StopDuringReply => {
            peer.write_u32(20).await?;
            peer.write_all(b"partial").await?;
        }
        History::StalledPeer | History::StalledController | History::StopDuringOutput => {
            // A full physical response cannot fit in the controller stdout pipe.
            // Do not consume it. Progress must still observe either endpoint loss.
            peer.write_all(&frame(FRAME)).await?;
            let mut entered = [0; 4];
            output.read_exact(&mut entered).await?;
            require(u32::from_be_bytes(entered) as usize == FRAME + 4)?;
        }
        _ => unreachable!(),
    }
    if matches!(
        case,
        History::StopDuringReply | History::StopDuringOutput | History::StopAfterCompletion
    ) {
        // Both endpoints stay open. Completion is the actual original helper
        // process wait, including all its native threads/overlapped handles.
        send(&mut input, b"STOP").await?;
        require(child.wait().await?.success())?;
        closed(&mut peer).await?;
    } else if matches!(case, History::StalledController) {
        drop(input);
        child.wait().await?;
        closed(&mut peer).await?;
    } else {
        drop(peer);
        let status = child.wait().await?;
        if matches!(case, History::PartialPeer) {
            require(!status.success())?;
        }
    }
    Ok(())
}

fn child() -> io::Result<Child> {
    Command::new(env!("CARGO_BIN_EXE_snakepit-local"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .kill_on_drop(true)
        .spawn()
}

async fn retire_after_failure(child: &mut Child) {
    // A kill request is not the original wait. Even assertion panic and a
    // logical history deadline retain this owner until actual native exit.
    let _ = child.start_kill();
    loop {
        match child.wait().await {
            Ok(_) => return,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => std::future::pending::<()>().await,
        }
    }
}

async fn history(case: History) {
    let mut child = child().unwrap();
    match timeout(
        Duration::from_secs(15),
        std::panic::AssertUnwindSafe(exercise(&mut child, case)).catch_unwind(),
    )
    .await
    {
        Ok(Ok(Ok(()))) => {}
        failure => {
            retire_after_failure(&mut child).await;
            panic!("{case:?}: native history failed after original child retirement {failure:?}");
        }
    }
}

#[cfg(target_os = "linux")]
fn handles() -> usize {
    std::fs::read_dir("/proc/self/fd").unwrap().count()
}

#[cfg(windows)]
fn handles() -> usize {
    use windows_sys::Win32::System::Threading::{GetCurrentProcess, GetProcessHandleCount};
    let mut count = 0;
    // SAFETY: current process pseudo-handle and a live writable DWORD.
    assert_ne!(
        unsafe { GetProcessHandleCount(GetCurrentProcess(), &mut count) },
        0
    );
    count as usize
}

fn histories(cases: &[History]) {
    // Drop the runtime before sampling process-wide handles, so asynchronous
    // I/O registration teardown is not mistaken for a leaked helper.
    tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .enable_time()
        .build()
        .unwrap()
        .block_on(async {
            for &case in cases {
                history(case).await;
            }
        });
}

#[test]
fn actual_local_carrier_histories() {
    // Descriptor counts are process-wide. Give this one measurement its own
    // exact test subprocess instead of serializing unrelated native tests or
    // comparing against descriptors concurrently owned by another test.
    if std::env::var_os("SNAKEPIT_LOCAL_DESCRIPTOR_ISOLATED").is_none() {
        let mut isolated = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["actual_local_carrier_histories", "--exact", "--nocapture"])
            .env("SNAKEPIT_LOCAL_DESCRIPTOR_ISOLATED", "1")
            .spawn()
            .expect("isolated descriptor process acquisition");
        let status = loop {
            match isolated.wait() {
                Ok(status) => break status,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                // Unknown original wait retains this process and blocks the
                // test's successful return; there is no next history.
                Err(_) => loop {
                    std::thread::park();
                },
            }
        };
        assert!(
            status.success(),
            "isolated original descriptor history failed"
        );
        return;
    }
    assert_eq!(
        std::env::var("SNAKEPIT_LOCAL_DESCRIPTOR_ISOLATED").unwrap(),
        "1"
    );
    histories(&[History::Roundtrip(FRAME)]);
    let baseline = handles();
    histories(&[
        History::Roundtrip(5),
        History::WrongPid,
        History::WrongProof,
        History::Oversize,
        History::PartialController,
        History::PartialPeer,
        History::StalledPeer,
        History::StalledController,
        History::StopBeforeBind,
        History::StopDuringReply,
        History::StopDuringOutput,
        History::Roundtrip(5),
    ]);
    assert!(
        handles() <= baseline,
        "descriptor or process handle leak across helper lifetimes"
    );
}

#[test]
fn native_local_cancellation_cuts() {
    histories(&[
        History::StopBeforePrep,
        History::StopBeforeBind,
        History::StopDuringProof,
        History::StopDuringWrite,
        History::StopDuringReply,
        History::StopDuringOutput,
        History::StopAfterCompletion,
        History::PreexpiredSend,
        History::DeadlineDuringWrite,
    ]);
}

#[test]
fn native_local_frame_bounds() {
    histories(&[
        History::ReplyTooLarge(32_768),
        History::ReplyTooLarge(256),
        History::ReplyTooLarge(FRAME),
        History::RequestTooLarge(32_768),
        History::RequestTooLarge(256),
        History::Roundtrip(FRAME),
    ]);
}

async fn independent_sibling(original: &mut Child, sibling: &mut Child) -> io::Result<()> {
    let mut input = original.stdin.take().unwrap();
    let mut output = original.stdout.take().unwrap();
    let mut boot = [0; 80];
    getrandom::fill(&mut boot).map_err(|_| io::Error::from(io::ErrorKind::Other))?;
    let mut setup = b"PREP".to_vec();
    setup.extend_from_slice(&10_000u32.to_be_bytes());
    setup.extend_from_slice(&boot);
    send(&mut input, &setup).await?;
    require(packet(&mut output).await? == b"bound")?;
    let mut binding = b"BIND".to_vec();
    binding.extend_from_slice(&std::process::id().to_be_bytes());
    send(&mut input, &binding).await?;
    let name = format!(
        "snakepit-{:032x}",
        u128::from_be_bytes(boot[..16].try_into().unwrap())
    );
    let mut peer = connect(&name)?;
    peer.write_all(&boot[16..48]).await?;
    let mut proof = [0; 32];
    peer.read_exact(&mut proof).await?;
    require(proof == boot[48..])?;
    require(packet(&mut output).await? == b"connected")?;
    let mut command = b"SEND".to_vec();
    command.extend_from_slice(&10_000u32.to_be_bytes());
    command.extend_from_slice(&(FRAME as u32).to_be_bytes());
    let request = frame(5);
    command.extend_from_slice(&request);
    send(&mut input, &command).await?;
    let mut entered = vec![0; request.len()];
    peer.read_exact(&mut entered).await?;
    require(entered == request && original.try_wait()?.is_none())?;
    // The original request has entered and cannot finish: this peer owns the
    // response barrier. A fresh independently authenticated native sibling
    // must complete before the original barrier or cancellation is released.
    exercise(sibling, History::Roundtrip(FRAME)).await?;
    require(original.try_wait()?.is_none())?;
    send(&mut input, b"STOP").await?;
    require(original.wait().await?.success())?;
    closed(&mut peer).await
}

#[test]
fn native_local_independent_sibling() {
    tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .enable_time()
        .build()
        .unwrap()
        .block_on(async {
            let mut original = child().unwrap();
            let mut sibling = match child() {
                Ok(child) => child,
                Err(_) => {
                    retire_after_failure(&mut original).await;
                    panic!("independent child acquisition failed after original child retirement");
                }
            };
            match timeout(
                Duration::from_secs(20),
                std::panic::AssertUnwindSafe(independent_sibling(&mut original, &mut sibling))
                    .catch_unwind(),
            )
            .await
            {
                Ok(Ok(Ok(()))) => {}
                _ => {
                    retire_after_failure(&mut original).await;
                    retire_after_failure(&mut sibling).await;
                    panic!("independent native sibling failed after original child retirement");
                }
            }
        });
}
