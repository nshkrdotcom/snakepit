//! Exercise the disposable helper and real local transport, without a TCP listener.
use std::{io, process::Stdio, time::Duration};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    process::{Child, Command},
    time::timeout,
};

const FRAME: usize = 8 * 1024 * 1024;
const LIMIT: usize = FRAME + 4;
static SERIAL: std::sync::Mutex<()> = std::sync::Mutex::new(());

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
    StopBeforeProof,
    StopStalledOutput,
    PrebindPeer,
}

async fn packet(input: &mut (impl AsyncRead + Unpin)) -> io::Result<Vec<u8>> {
    let size = input.read_u32().await? as usize;
    assert!((1..=LIMIT).contains(&size));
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
        Ok(_) => panic!("unexpected bytes after denial"),
    }
}

async fn exercise(child: &mut Child, case: History) -> io::Result<()> {
    let mut input = child.stdin.take().unwrap();
    let mut output = child.stdout.take().unwrap();
    match case {
        History::Oversize | History::PartialController => {
            let prefix = ((LIMIT + 9) as u32).to_be_bytes();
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
    assert_eq!(packet(&mut output).await?, b"bound");
    let name = format!(
        "snakepit-{:032x}",
        u128::from_be_bytes(boot[..16].try_into().unwrap())
    );
    if matches!(case, History::StopBeforeBind) {
        send(&mut input, b"STOP").await?;
        assert!(child.wait().await?.success());
        assert!(connect(&name).is_err(), "the original listener must actually be retired");
        return Ok(());
    }
    let mut early = if matches!(case, History::PrebindPeer) {
        let mut peer = connect(&name)?;
        peer.write_all(&boot[16..48]).await?;
        // A causal pre-BIND cut, with no timing delay: a real peer has supplied
        // its proof, but the helper cannot authenticate or publish a receipt
        // before the acquired child PID is bound by the controller.
        std::future::poll_fn(|cx| {
            let mut byte = [0u8; 1];
            let mut buffer = tokio::io::ReadBuf::new(&mut byte);
            assert!(matches!(std::pin::Pin::new(&mut peer).poll_read(cx, &mut buffer), std::task::Poll::Pending));
            std::task::Poll::Ready(())
        }).await;
        Some(peer)
    } else { None };
    let mut binding=b"BIND".to_vec();binding.extend_from_slice(&expected.to_be_bytes());
    send(&mut input,&binding).await?;
    let mut peer = match early.take() { Some(peer) => peer, None => connect(&name)? };
    if matches!(case, History::StopBeforeProof) {
        send(&mut input, b"STOP").await?;
        assert!(child.wait().await?.success());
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
        assert!(!child.wait().await?.success());
        return Ok(());
    }
    if !matches!(case, History::PrebindPeer) { peer.write_all(&boot[16..48]).await?; }
    let mut proof = [0; 32];
    peer.read_exact(&mut proof).await?;
    assert_eq!(proof, boot[48..]);
    assert_eq!(packet(&mut output).await?, b"connected");

    let data = frame(match case {
        History::Roundtrip(size) => size,
        _ => 5,
    });
    let mut command=b"SEND".to_vec();command.extend_from_slice(&5000u32.to_be_bytes());command.extend_from_slice(&data);
    send(&mut input, &command).await?;
    let mut received = vec![0; data.len()];
    peer.read_exact(&mut received).await?;
    assert_eq!(received, data);
    match case {
        History::Roundtrip(_) | History::PrebindPeer => {
            peer.write_all(&data).await?;
            assert_eq!(packet(&mut output).await?, data);
        }
        History::PartialPeer => {
            peer.write_u32(20).await?;
            peer.write_all(b"partial").await?;
        }
        History::StalledPeer | History::StalledController | History::StopStalledOutput => {
            // A full physical response cannot fit in the controller stdout pipe.
            // Do not consume it. Progress must still observe either endpoint loss.
            peer.write_all(&frame(FRAME)).await?;
        }
        _ => unreachable!(),
    }
    if matches!(case, History::StopStalledOutput) {
        send(&mut input, b"STOP").await?;
        assert!(child.wait().await?.success());
        closed(&mut peer).await?;
    } else if matches!(case, History::StalledController) {
        drop(input);
        child.wait().await?;
        closed(&mut peer).await?;
    } else {
        drop(peer);
        let status = child.wait().await?;
        if matches!(case, History::PartialPeer) {
            assert!(!status.success());
        }
    }
    Ok(())
}

async fn history(case: History) {
    let mut child = Command::new(env!("CARGO_BIN_EXE_snakepit-local"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    match timeout(Duration::from_secs(15), exercise(&mut child, case)).await {
        Ok(Ok(())) => {}
        failed => {
            // Await reaping on a failing history as well. Timeout bounds failure,
            // never sequences two test actions.
            let _ = child.kill().await;
            panic!("{case:?}: {failed:?}");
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
    let _serial = SERIAL.lock().unwrap();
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
        History::StopBeforeProof,
        History::StopStalledOutput,
        History::PrebindPeer,
        History::Roundtrip(5),
    ]);
    assert!(
        handles() <= baseline,
        "descriptor or process handle leak across helper lifetimes"
    );
}

// Each branch has its own exact native producer ID. The aggregate test above
// also retains the original cumulative process/descriptor leak guarantee.
macro_rules! witness {
    ($name:ident, $case:expr) => { #[test] fn $name() { let _serial = SERIAL.lock().unwrap(); histories(&[$case]); } };
}
witness!(native_local_full_frame_roundtrip, History::Roundtrip(FRAME));
witness!(native_local_wrong_pid, History::WrongPid);
witness!(native_local_wrong_proof, History::WrongProof);
witness!(native_local_oversize_before_body, History::Oversize);
witness!(native_local_partial_controller, History::PartialController);
witness!(native_local_partial_peer, History::PartialPeer);
witness!(native_local_stalled_peer, History::StalledPeer);
witness!(native_local_stalled_controller, History::StalledController);
witness!(native_local_stop_before_bind_retires_listener, History::StopBeforeBind);
witness!(native_local_stop_before_proof_retires_peer, History::StopBeforeProof);
witness!(native_local_stop_bypasses_blocked_output, History::StopStalledOutput);
witness!(native_local_prebind_peer_waits_for_exact_pid, History::PrebindPeer);
