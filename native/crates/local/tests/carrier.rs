//! Exercise the disposable helper and real local transport, without a TCP listener.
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
    if matches!(case, History::StopBeforeBind) {
        send(&mut input, b"STOP").await?;
        assert!(child.wait().await?.success());
        return Ok(());
    }
    let name = format!(
        "snakepit-{:032x}",
        u128::from_be_bytes(boot[..16].try_into().unwrap())
    );
    let mut binding=b"BIND".to_vec();binding.extend_from_slice(&expected.to_be_bytes());
    send(&mut input,&binding).await?;
    let mut peer = connect(&name)?;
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
    peer.write_all(&boot[16..48]).await?;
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
        History::Roundtrip(_) => {
            peer.write_all(&data).await?;
            assert_eq!(packet(&mut output).await?, data);
        }
        History::PartialPeer | History::StopDuringReply => {
            peer.write_u32(20).await?;
            peer.write_all(b"partial").await?;
        }
        History::StalledPeer | History::StalledController | History::StopDuringOutput => {
            // A full physical response cannot fit in the controller stdout pipe.
            // Do not consume it. Progress must still observe either endpoint loss.
            peer.write_all(&frame(FRAME)).await?;
        }
        _ => unreachable!(),
    }
    if matches!(case, History::StopDuringReply | History::StopDuringOutput) {
        // Both endpoints stay open. Completion is the actual original helper
        // process wait, including all its native threads/overlapped handles.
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
