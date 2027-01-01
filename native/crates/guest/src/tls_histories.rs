//! Native TLS effect histories selected by the source-owned Q-17 producer.
//! The producer creates private certificates through its bounded command owner;
//! this test code neither creates credentials nor changes process environment.
use super::*;
use crate::deadline_io::{read_exact, write_all};
use std::{fs, path::PathBuf, sync::mpsc, thread, time::Duration};

fn fixture(name: &str) -> Vec<u8> {
    let root = PathBuf::from(
        std::env::var_os("SNAKEPIT_TLS_QUALIFICATION_INPUT")
            .expect("Q-17 must supply its actual private certificate directory"),
    );
    assert!(root.is_absolute());
    let path = root.join(name);
    let metadata = fs::symlink_metadata(&path).unwrap();
    assert!(metadata.is_file() && metadata.len() > 0 && metadata.len() <= 262_144);
    fs::read(path).unwrap()
}
fn config(role: TlsRole, port: u16) -> TlsConfig {
    let name = if role == TlsRole::Accept {
        "service"
    } else {
        "controller"
    };
    let peer = if role == TlsRole::Accept {
        "controller"
    } else {
        "service"
    };
    TlsConfig {
        role,
        address: "127.0.0.1".into(),
        port,
        peer_name: format!("foundation.{peer}.invalid"),
        certificates_der: vec![fixture(&format!("{name}.der"))],
        private_key_der: fixture(&format!("{name}.key.der")),
        trust_roots_der: vec![fixture("ca.der")],
        expected_peer_leaf_sha256: Some(Sha256::digest(fixture(&format!("{peer}.der"))).into()),
    }
}
struct Joined<T>(Option<thread::JoinHandle<T>>);
impl<T> Joined<T> {
    fn join(mut self) -> thread::Result<T> {
        self.0.take().unwrap().join()
    }
}
impl<T> Drop for Joined<T> {
    fn drop(&mut self) {
        if let Some(worker) = self.0.take() {
            let _ = worker.join();
        }
    }
}
fn end() -> Instant {
    Instant::now() + Duration::from_secs(4)
}
fn listener(config: &TlsConfig, deadline: Instant) -> Listener {
    Listener::new(config, deadline).unwrap()
}
fn port(listener: &Listener) -> u16 {
    listener
        .socket
        .as_ref()
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}
fn pair() -> (Tls, Tls) {
    let deadline = end();
    let mut accepting = listener(&config(TlsRole::Accept, 0), deadline);
    let selected_port = port(&accepting);
    let server = Joined(Some(thread::spawn(move || {
        let peer = accepting.candidate(deadline).unwrap();
        accepting.selected();
        assert!(accepting.socket.is_none());
        peer
    })));
    let client = Tls::dial(&config(TlsRole::Dial, selected_port), deadline);
    let server = server
        .join()
        .expect("original handshake worker must retire");
    (client.unwrap(), server)
}
fn client_with_alpn(config: &TlsConfig, alpn: &[u8], deadline: Instant) -> io::Result<Tls> {
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut tls = ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|_| invalid())?
        .with_root_certificates(roots(config)?)
        .with_client_auth_cert(certificates(config)?, key(config)?)
        .map_err(|_| invalid())?;
    tls.alpn_protocols = vec![alpn.to_vec()];
    tls.enable_early_data = false;
    let connection = ClientConnection::new(
        Arc::new(tls),
        ServerName::try_from(config.peer_name.clone()).map_err(|_| invalid())?,
    )
    .map_err(|_| invalid())?;
    let stream = TcpStream::connect_timeout(
        &SocketAddr::new(numeric(&config.address, false)?, config.port),
        remaining(deadline)?,
    )?;
    Tls::handshake(Connection::Client(connection), stream, config, deadline)
}
fn dispose(result: io::Result<Tls>, deadline: Instant) {
    if let Ok(mut peer) = result {
        let _ = peer.retire(deadline);
    }
}
fn timeout(error: io::Error) {
    assert!(
        matches!(
            error.kind(),
            io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock
        ),
        "{error:?}"
    );
}

fn small_buffers(peer: &Tls) {
    // Bound these original sockets, independently of host TCP auto-tuning.
    #[cfg(target_os = "linux")]
    {
        use std::os::fd::AsRawFd;
        let size: libc::c_int = 4096;
        for option in [libc::SO_SNDBUF, libc::SO_RCVBUF] {
            // SAFETY: this live socket and integer remain owned through the
            // complete synchronous setsockopt operation.
            assert_eq!(
                unsafe {
                    libc::setsockopt(
                        peer.socket.stream.as_raw_fd(),
                        libc::SOL_SOCKET,
                        option,
                        (&size as *const libc::c_int).cast(),
                        std::mem::size_of_val(&size) as libc::socklen_t,
                    )
                },
                0
            );
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawSocket;
        use windows_sys::Win32::Networking::WinSock::{
            setsockopt, SOL_SOCKET, SO_RCVBUF, SO_SNDBUF,
        };
        let size: i32 = 4096;
        for option in [SO_SNDBUF, SO_RCVBUF] {
            // SAFETY: the live owned socket and integer are valid throughout
            // this synchronous operation; no handle is transferred.
            assert_eq!(
                unsafe {
                    setsockopt(
                        peer.socket.stream.as_raw_socket() as _,
                        SOL_SOCKET,
                        option,
                        (&size as *const i32).cast(),
                        std::mem::size_of_val(&size) as i32,
                    )
                },
                0
            );
        }
    }
}

#[test]
fn native_tls_mutual_authentication_and_buffered_plaintext() {
    let (mut client, mut server) = pair();
    assert_eq!(
        client.connection.protocol_version(),
        Some(rustls::ProtocolVersion::TLSv1_3)
    );
    assert_eq!(
        server.connection.alpn_protocol(),
        Some(b"snakepit-guest/4".as_slice())
    );
    write_all(&mut client, b"abcdef", end()).unwrap();
    let mut prefix = [0; 1];
    read_exact(&mut server, &mut prefix, end()).unwrap();
    assert_eq!(&prefix, b"a");
    let mut buffered = [0; 5];
    read_exact(&mut server, &mut buffered, end()).unwrap();
    assert_eq!(&buffered, b"bcdef");
    write_all(&mut server, b"reply", end()).unwrap();
    read_exact(&mut client, &mut buffered, end()).unwrap();
    assert_eq!(&buffered, b"reply");
    client.retire(end()).unwrap();
    let _ = server.retire(end());
}

#[test]
fn native_tls_identity_alpn_and_untrusted_chain_refuse() {
    for attack in ["identity", "pin", "chain", "alpn"] {
        let deadline = end();
        let mut server_config = config(TlsRole::Accept, 0);
        if attack == "pin" {
            server_config.expected_peer_leaf_sha256 = Some([7; 32]);
        }
        let mut accepting = listener(&server_config, deadline);
        let selected_port = port(&accepting);
        let server = Joined(Some(thread::spawn(move || accepting.candidate(deadline))));
        let mut client_config = config(TlsRole::Dial, selected_port);
        if attack == "identity" {
            client_config.peer_name = "unapproved.invalid".into();
        }
        if attack == "chain" {
            client_config.trust_roots_der = vec![fixture("other.der")];
        }
        let client = if attack == "alpn" {
            client_with_alpn(&client_config, b"snakepit-guest/3", deadline)
        } else {
            Tls::dial(&client_config, deadline)
        };
        let incoming = server
            .join()
            .expect("failed handshake worker must actually exit");
        assert!(
            incoming.is_err(),
            "{attack} admitted the service-side conversation"
        );
        if attack != "pin" {
            assert!(
                client.is_err(),
                "{attack} admitted the controller-side conversation"
            );
        }
        dispose(client, deadline);
    }
}

#[test]
fn native_tls_candidate_limit_and_original_readiness() {
    let deadline = end();
    let mut accepting = listener(&config(TlsRole::Accept, 0), deadline);
    let selected_port = port(&accepting);
    let (observed, events) = mpsc::sync_channel(4);
    let server = Joined(Some(thread::spawn(move || {
        for expected in 1..=4 {
            assert!(accepting.candidate(deadline).is_err());
            assert_eq!(accepting.count, expected);
            observed.send(expected).unwrap();
        }
        assert!(accepting.candidate(deadline).is_err());
        assert_eq!(accepting.count, 4);
        accepting.selected();
        assert!(accepting.socket.is_none());
    })));
    for expected in 1..=4 {
        assert!(
            client_with_alpn(&config(TlsRole::Dial, selected_port), b"wrong/1", deadline).is_err()
        );
        assert_eq!(
            events.recv_timeout(remaining(deadline).unwrap()).unwrap(),
            expected
        );
    }
    server
        .join()
        .expect("original accept owner must retire after the finite candidate budget");
    assert!(TcpStream::connect_timeout(
        &SocketAddr::new(numeric("127.0.0.1", false).unwrap(), selected_port),
        Duration::from_millis(100)
    )
    .is_err());
}

#[test]
fn native_tls_partial_frame_and_nonreading_write_preserve_end() {
    let (mut client, mut server) = pair();
    small_buffers(&client);
    small_buffers(&server);
    write_all(&mut client, b"x", end()).unwrap();
    let mut header = [0; 4];
    let original = Instant::now() + Duration::from_millis(40);
    timeout(read_exact(&mut server, &mut header, original).unwrap_err());
    assert!(Instant::now() >= original);
    assert_eq!(header[0], b'x');
    write_all(&mut client, b"body", end()).unwrap();
    let original = Instant::now() + Duration::from_millis(40);
    let mut body = [0; 16];
    timeout(read_exact(&mut server, &mut body, original).unwrap_err());
    assert_eq!(&body[..4], b"body");
    assert!(Instant::now() >= original);
    // The same authenticated peer stays alive and deliberately never reads.
    // This is a real kernel/TLS write bound, not an emulated WANT condition.
    let original = Instant::now() + Duration::from_millis(50);
    timeout(write_all(&mut client, &vec![0x42; 8 * 1024 * 1024], original).unwrap_err());
    assert!(Instant::now() >= original);
    let _ = client.retire(original);
    let _ = server.retire(original);
}

#[test]
fn native_tls_preexpired_operations_do_not_write_a_prefix() {
    let (mut client, mut server) = pair();
    let expired = Instant::now() - Duration::from_millis(1);
    timeout(write_all(&mut client, b"forbidden", expired).unwrap_err());
    timeout(read_exact(&mut client, &mut [0; 1], expired).unwrap_err());
    // A distinct still-admissible phase proves the expired operation sent no
    // prefix. Driver grant retirement is separately owned by the SDK suite.
    write_all(&mut client, b"marker", end()).unwrap();
    let mut marker = [0; 6];
    read_exact(&mut server, &mut marker, end()).unwrap();
    assert_eq!(&marker, b"marker");
    let _ = client.retire(end());
    let _ = server.retire(end());
}

#[test]
fn native_tls_stale_socket_and_close_do_not_wait_for_peer() {
    let (mut client, mut server) = pair();
    let original = Instant::now();
    server.retire(original).unwrap();
    drop(server); // Actual original descriptor disposal, distinct from shutdown.
    let result = client.read(&mut [0; 1], end());
    assert!(matches!(result, Ok(0)) || result.is_err());
    drop(client);
    // An independently alive pair still makes progress after the failed lane.
    let (mut sibling, mut peer) = pair();
    write_all(&mut sibling, b"sibling", end()).unwrap();
    let mut marker = [0; 7];
    read_exact(&mut peer, &mut marker, end()).unwrap();
    assert_eq!(&marker, b"sibling");
    let _ = sibling.retire(end());
    let _ = peer.retire(end());
}

#[test]
fn native_tls_wrong_role_is_refused_before_acquisition() {
    assert!(Listener::new(&config(TlsRole::Dial, 1), end()).is_err());
    assert!(Tls::dial(&config(TlsRole::Accept, 0), end()).is_err());
    let mut unpinned = config(TlsRole::Accept, 0);
    unpinned.expected_peer_leaf_sha256 = None;
    assert!(Listener::new(&unpinned, end()).is_err());
    let expired = Instant::now() - Duration::from_millis(1);
    assert!(Tls::dial(&config(TlsRole::Dial, 1), expired).is_err());
    assert!(Listener::new(&config(TlsRole::Accept, 0), expired).is_err());
}
