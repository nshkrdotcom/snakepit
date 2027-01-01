//! Explicit TLS1.3/mTLS over numeric routes. No resolver or application replay.
use crate::{
    deadline_io::{remaining, DeadlineIo, DeadlineTcp},
    TlsConfig, TlsRole,
};
use rustls::{
    pki_types::{CertificateDer, PrivateKeyDer, ServerName},
    ClientConfig, ClientConnection, Connection, RootCertStore, ServerConfig, ServerConnection,
};
use sha2::{Digest, Sha256};
use std::{
    io::{self, Read, Write},
    net::{IpAddr, SocketAddr, TcpListener, TcpStream},
    sync::Arc,
    time::Instant,
};

const ALPN: &[u8] = b"snakepit-guest/4";

fn provider() -> Arc<rustls::crypto::CryptoProvider> {
    // Pin the same provider as the Sub agent regardless of the embedding process.
    #[expect(
        deprecated,
        reason = "The supported ring profile uses classical key exchange"
    )]
    let provider = rustls::crypto::ring::default_provider();
    Arc::new(provider)
}

fn invalid() -> io::Error {
    io::ErrorKind::InvalidInput.into()
}
fn permission() -> io::Error {
    io::ErrorKind::PermissionDenied.into()
}

pub(crate) fn numeric(value: &str, bind: bool) -> io::Result<IpAddr> {
    if value.is_empty()
        || value.len() > 39
        || !value.is_ascii()
        || value.chars().any(|c| matches!(c, '%' | '[' | ']' | ' '))
        || value.contains(':') && value.contains('.')
    {
        return Err(invalid());
    }
    if !value.contains(':')
        && (value.split('.').count() != 4
            || value
                .split('.')
                .any(|s| s.parse::<u8>().map_or(true, |n| n.to_string() != s)))
    {
        return Err(invalid());
    }
    let parsed: IpAddr = value.parse().map_err(|_| invalid())?;
    if !bind && (parsed.is_unspecified() || parsed.is_multicast()) {
        return Err(invalid());
    }
    Ok(parsed)
}
fn roots(config: &TlsConfig) -> io::Result<RootCertStore> {
    let mut roots = RootCertStore::empty();
    let mut total = 0usize;
    for cert in &config.trust_roots_der {
        total = total.checked_add(cert.len()).ok_or_else(invalid)?;
        if total > 262144 {
            return Err(invalid());
        }
        roots
            .add(CertificateDer::from(cert.clone()))
            .map_err(|_| invalid())?;
    }
    if roots.is_empty() {
        return Err(invalid());
    }
    Ok(roots)
}
fn key(config: &TlsConfig) -> io::Result<PrivateKeyDer<'static>> {
    if config.private_key_der.len() > 32768 {
        return Err(invalid());
    }
    PrivateKeyDer::try_from(config.private_key_der.clone()).map_err(|_| invalid())
}
fn certificates(config: &TlsConfig) -> io::Result<Vec<CertificateDer<'static>>> {
    if config.certificates_der.is_empty()
        || config.certificates_der.len() > 16
        || config.certificates_der.iter().map(Vec::len).sum::<usize>() > 262144
    {
        return Err(invalid());
    }
    Ok(config
        .certificates_der
        .iter()
        .cloned()
        .map(CertificateDer::from)
        .collect())
}

pub(crate) struct Tls {
    connection: Connection,
    socket: DeadlineTcp,
    closed: bool,
}
impl Tls {
    fn handshake(
        connection: Connection,
        stream: TcpStream,
        config: &TlsConfig,
        end: Instant,
    ) -> io::Result<Self> {
        let mut value = Self {
            connection,
            socket: DeadlineTcp {
                stream,
                end,
                read_budget: Some(262144),
            },
            closed: false,
        };
        value.connection.set_buffer_limit(Some(262144));
        while value.connection.is_handshaking() {
            remaining(end)?;
            value.connection.complete_io(&mut value.socket)?;
        }
        remaining(end)?;
        if value.connection.protocol_version() != Some(rustls::ProtocolVersion::TLSv1_3)
            || value.connection.alpn_protocol() != Some(ALPN)
        {
            return Err(permission());
        }
        if let Some(expected) = config.expected_peer_leaf_sha256 {
            let certificate = value
                .connection
                .peer_certificates()
                .and_then(|c| c.first())
                .ok_or_else(permission)?;
            if Sha256::digest(certificate.as_ref()).as_slice() != expected {
                return Err(permission());
            }
        } else if config.role == TlsRole::Accept {
            // Server-side controller identity is a trusted profile's named
            // leaf pin in addition to WebPKI client-chain authentication.
            return Err(permission());
        }
        value.socket.read_budget = None;
        remaining(end)?;
        Ok(value)
    }
    pub(crate) fn dial(config: &TlsConfig, end: Instant) -> io::Result<Self> {
        Self::dial_with_alpn(config, end, ALPN)
    }

    fn dial_with_alpn(config: &TlsConfig, end: Instant, alpn: &[u8]) -> io::Result<Self> {
        if config.role != TlsRole::Dial || config.port == 0 {
            return Err(invalid());
        }
        let host = numeric(&config.address, false)?;
        let name = ServerName::try_from(config.peer_name.clone()).map_err(|_| invalid())?;
        let mut tls = ClientConfig::builder_with_provider(provider())
            .with_protocol_versions(&[&rustls::version::TLS13])
            .map_err(|_| invalid())?
            .with_root_certificates(roots(config)?)
            .with_client_auth_cert(certificates(config)?, key(config)?)
            .map_err(|_| invalid())?;
        tls.alpn_protocols = vec![alpn.to_vec()];
        tls.enable_early_data = false;
        let stream =
            TcpStream::connect_timeout(&SocketAddr::new(host, config.port), remaining(end)?)?;
        let connection = ClientConnection::new(Arc::new(tls), name).map_err(|_| invalid())?;
        Self::handshake(Connection::Client(connection), stream, config, end)
    }
}
impl DeadlineIo for Tls {
    fn read(&mut self, bytes: &mut [u8], end: Instant) -> io::Result<usize> {
        self.socket.end = end;
        loop {
            remaining(end)?;
            match self.connection.reader().read(bytes) {
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    self.connection.complete_io(&mut self.socket)?;
                }
                result => return result,
            }
        }
    }
    fn write(&mut self, bytes: &[u8], end: Instant) -> io::Result<usize> {
        self.socket.end = end;
        remaining(end)?;
        let n = self.connection.writer().write(bytes)?;
        while self.connection.wants_write() {
            remaining(end)?;
            self.connection.write_tls(&mut self.socket)?;
        }
        Ok(n)
    }
    fn retire(&mut self, end: Instant) -> io::Result<()> {
        if !self.closed {
            self.closed = true;
            self.socket.end = end;
            self.connection.send_close_notify();
            while self.connection.wants_write() && remaining(end).is_ok() {
                if self.connection.write_tls(&mut self.socket).is_err() {
                    break;
                }
            }
            self.socket.stream.shutdown(std::net::Shutdown::Both)?;
        }
        Ok(())
    }
}

pub(crate) struct Listener {
    socket: Option<TcpListener>,
    config: TlsConfig,
    tls: Arc<ServerConfig>,
    count: u8,
}
impl Listener {
    pub(crate) fn new(config: &TlsConfig, _end: Instant) -> io::Result<Self> {
        remaining(_end)?;
        if config.role != TlsRole::Accept || config.expected_peer_leaf_sha256.is_none() {
            return Err(invalid());
        }
        let provider = provider();
        let verifier = rustls::server::WebPkiClientVerifier::builder_with_provider(
            Arc::new(roots(config)?),
            Arc::clone(&provider),
        )
        .build()
        .map_err(|_| invalid())?;
        let mut tls = ServerConfig::builder_with_provider(provider)
            .with_protocol_versions(&[&rustls::version::TLS13])
            .map_err(|_| invalid())?
            .with_client_cert_verifier(verifier)
            .with_single_cert(certificates(config)?, key(config)?)
            .map_err(|_| invalid())?;
        tls.alpn_protocols = vec![ALPN.to_vec()];
        tls.max_early_data_size = 0;
        remaining(_end)?;
        let socket = TcpListener::bind(SocketAddr::new(
            numeric(&config.address, true)?,
            config.port,
        ))?;
        socket.set_nonblocking(true)?;
        remaining(_end)?;
        #[cfg(snakepit_qualification)]
        crate::qualification::listener_bound(socket.local_addr()?.port(), _end)?;
        Ok(Self {
            socket: Some(socket),
            config: config.clone(),
            tls: Arc::new(tls),
            count: 0,
        })
    }
    pub(crate) fn candidate(&mut self, end: Instant) -> io::Result<Tls> {
        if self.count >= 4 {
            return Err(permission());
        }
        let listener = self.socket.as_ref().ok_or_else(permission)?;
        loop {
            remaining(end)?;
            match listener.accept() {
                Ok((stream, _)) => {
                    self.count += 1;
                    // Winsock inherits the listener mode. DeadlineTcp uses
                    // blocking streams with the remaining budget per syscall.
                    stream.set_nonblocking(false)?;
                    let connection =
                        ServerConnection::new(Arc::clone(&self.tls)).map_err(|_| invalid())?;
                    return Tls::handshake(
                        Connection::Server(connection),
                        stream,
                        &self.config,
                        end,
                    );
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => wait_listener(listener, end)?,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(e) => return Err(e),
            }
        }
    }
    pub(crate) fn selected(&mut self) {
        self.socket.take();
    }
}
#[cfg(target_os = "linux")]
fn wait_listener(listener: &TcpListener, end: Instant) -> io::Result<()> {
    use std::os::fd::AsRawFd;
    crate::deadline_io::wait(listener.as_raw_fd(), libc::POLLIN, end)
}
#[cfg(windows)]
fn wait_listener(listener: &TcpListener, end: Instant) -> io::Result<()> {
    use std::os::windows::io::AsRawSocket;
    use windows_sys::Win32::Networking::WinSock::{
        WSAGetLastError, WSAPoll, POLLRDNORM, SOCKET_ERROR, WSAPOLLFD,
    };
    loop {
        let timeout = remaining(end)?
            .as_millis()
            .saturating_add(1)
            .min(i32::MAX as u128) as i32;
        let mut f = WSAPOLLFD {
            fd: listener.as_raw_socket() as _,
            events: POLLRDNORM,
            revents: 0,
        };
        // SAFETY: exactly one initialized socket descriptor, owned listener live.
        let n = unsafe { WSAPoll(&mut f, 1, timeout) };
        if n > 0 {
            return Ok(());
        }
        if n == SOCKET_ERROR {
            return Err(io::Error::from_raw_os_error(unsafe { WSAGetLastError() }));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn numeric_route_grammar_refuses_every_hostname_before_socket_creation() {
        for input in [
            "localhost",
            "127.00.0.1",
            "+127.0.0.1",
            "[::1]",
            "fe80::1%3",
            "::ffff:127.0.0.1",
            "0.0.0.0",
            "::",
            "224.0.0.1",
        ] {
            assert!(numeric(input, false).is_err(), "{input}");
        }
        assert_eq!(
            numeric("127.0.0.1", false).unwrap(),
            IpAddr::V4(std::net::Ipv4Addr::LOCALHOST)
        );
        assert_eq!(
            numeric("::1", false).unwrap(),
            IpAddr::V6(std::net::Ipv6Addr::LOCALHOST)
        );
        assert!(numeric("::", true).is_ok());
    }
}

#[cfg(all(test, snakepit_tls_qualification))]
#[path = "tls_histories.rs"]
mod native_histories;
