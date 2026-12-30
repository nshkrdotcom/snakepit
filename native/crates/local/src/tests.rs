use super::*;
use futures_util::future::join;
use std::io::Cursor;

fn runtime() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .enable_time()
        .build()
        .unwrap()
}

#[test]
fn carrier_includes_the_inner_prefix() {
    let mut frame = vec![0; LIMIT];
    frame[..4].copy_from_slice(&(FRAME_LIMIT as u32).to_be_bytes());
    assert!(physical(&frame).is_ok());
    let mut packet_bytes = (LIMIT as u32).to_be_bytes().to_vec();
    packet_bytes.extend(&frame);
    assert_eq!(packet(&mut Cursor::new(packet_bytes)).unwrap(), frame);
    let too_large = ((LIMIT + 1) as u32).to_be_bytes();
    assert!(packet(&mut Cursor::new(too_large)).is_err());
    assert!(physical(&frame[..frame.len() - 1]).is_err());
}

#[test]
fn partial_frame_and_invalid_length_are_terminal() {
    assert!(packet(&mut Cursor::new([0, 0, 0])).is_err());
    assert!(packet(&mut Cursor::new([0, 0, 0, 0])).is_err());
    assert!(physical(&[0, 0, 0, 5, 0]).is_err());
}

#[test]
fn peer_eof_interrupts_stalled_output() {
    runtime().block_on(async {
        let (tx, mut rx) = mpsc::channel(1);
        let output = OutputOwner { tx };
        let (mut peer, client) = tokio::io::duplex(64);
        let write = output.peer(&mut peer, b"connected".to_vec());
        let close = async {
            let pending = rx.recv().await.unwrap();
            drop(client);
            // Keep the writer receipt unresolved while peer EOF is observed.
            pending
        };
        let (result, pending) = join(write, close).await;
        assert!(result.is_err());
        drop(pending);
    });
}

#[test]
fn controller_eof_interrupts_stalled_output() {
    runtime().block_on(async {
        let (tx, mut rx) = mpsc::channel(1);
        let output = OutputOwner { tx };
        let (stop, closed) = oneshot::channel();
        let work = controlled(closed, output.write(b"bound".to_vec()));
        let close = async {
            let pending = rx.recv().await.unwrap();
            stop.send(()).unwrap();
            pending
        };
        let (result, pending) = join(work, close).await;
        assert!(result.is_ok());
        drop(pending);
    });
}

#[test]
fn stalled_output_has_a_progress_deadline() {
    runtime().block_on(async {
        let (tx, _rx) = mpsc::channel(1);
        let output = OutputOwner { tx };
        let result = output
            .until(b"bound".to_vec(), tokio::time::Instant::now())
            .await;
        assert_eq!(result.unwrap_err().kind(), io::ErrorKind::TimedOut);
    });
}

#[test]
fn reject_wrong_proof_before_sending_credentials() {
    runtime().block_on(async {
        let (mut peer, mut client) = tokio::io::duplex(64);
        let (_tx, rx) = mpsc::channel(1);
        let (tx, _output) = mpsc::channel(1);
        client.write_all(&[1; 32]).await.unwrap();
        let error = relay(&mut peer, &[2; 64], rx, &OutputOwner { tx })
            .await
            .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        drop(peer);
        assert_eq!(client.read(&mut [0]).await.unwrap(), 0);
    });
}

#[test]
fn same_user_with_wrong_peer_pid_is_rejected_before_bootstrap() {
    runtime().block_on(async {
        let me = std::process::id();
        let name = format!("snakepit-test-{me}");
        let (tx, mut rx) = mpsc::channel(1);
        let output = OutputOwner { tx };
        let connect = async {
            let bound = rx.recv().await.unwrap();
            assert_eq!(bound.data, b"bound");
            bound.done.send(Ok(())).unwrap();
            #[cfg(target_os = "linux")]
            {
                use std::os::{
                    linux::net::SocketAddrExt,
                    unix::net::{SocketAddr, UnixStream},
                };
                UnixStream::connect_addr(&SocketAddr::from_abstract_name(&name).unwrap()).unwrap()
            }
            #[cfg(windows)]
            {
                tokio::net::windows::named_pipe::ClientOptions::new()
                    .open(format!(r"\\.\pipe\{name}"))
                    .unwrap()
            }
        };
        #[cfg(target_os = "linux")]
        let server = accept(&name, me + 1, &output);
        #[cfg(windows)]
        let server = pipe::accept(&name, me + 1, &output);
        let (result, _peer) = join(server, connect).await;
        assert!(matches!(result, Err(e) if e.kind() == io::ErrorKind::InvalidData));
    });
}
