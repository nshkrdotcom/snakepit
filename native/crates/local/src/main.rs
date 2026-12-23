//! One disposable server per local guest. The controller port uses packet: 4.
//! No guest traffic or launch credentials in arguments, environment or logs.
use futures_util::future::{Either, select};
use std::{
    io::{self, Read, Write},
    pin::pin,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::{mpsc, oneshot},
};

const LIMIT: usize = 8 * 1024 * 1024;
fn invalid() -> io::Error {
    io::ErrorKind::InvalidData.into()
}

fn packet(input: &mut impl Read) -> io::Result<Vec<u8>> {
    let mut len = [0; 4];
    input.read_exact(&mut len)?;
    let n = u32::from_be_bytes(len) as usize;
    if n == 0 || n > LIMIT {
        return Err(invalid());
    }
    let mut body = vec![0; n];
    input.read_exact(&mut body)?;
    Ok(body)
}

fn send(data: &[u8]) -> io::Result<()> {
    let mut out = io::stdout().lock();
    out.write_all(&(data.len() as u32).to_be_bytes())?;
    out.write_all(data)?;
    out.flush()
}

#[cfg(target_os = "linux")]
async fn accept(name: &str, pid: u32) -> io::Result<tokio::net::UnixStream> {
    use std::os::{
        linux::net::SocketAddrExt,
        unix::net::{SocketAddr, UnixListener},
    };
    let server = UnixListener::bind_addr(&SocketAddr::from_abstract_name(name)?)?;
    server.set_nonblocking(true)?;
    let server = tokio::net::UnixListener::from_std(server)?;
    send(b"bound")?;
    let (peer, _) = server.accept().await?;
    let cred = peer.peer_cred()?;
    // SAFETY: geteuid has no arguments or preconditions.
    if cred.pid() != Some(pid as i32) || cred.uid() != unsafe { libc::geteuid() } {
        return Err(invalid());
    }
    Ok(peer)
}

#[cfg(windows)]
mod pipe {
    use super::*;
    use std::{
        os::windows::io::AsRawHandle,
        ptr::{null, null_mut},
    };
    use tokio::net::windows::named_pipe::{NamedPipeServer, ServerOptions};
    use windows_sys::Win32::{
        Foundation::LocalFree,
        Security::{
            Authorization::ConvertStringSecurityDescriptorToSecurityDescriptorW,
            SECURITY_ATTRIBUTES,
        },
        System::{IO::CancelIoEx, Pipes::GetNamedPipeClientProcessId},
    };
    pub struct Server(pub NamedPipeServer);
    impl Drop for Server {
        fn drop(&mut self) {
            // SAFETY: cancel only this live disposable pipe. Tokio retains ownership
            // of pending buffers. Never reuse the handle for a second connection.
            unsafe {
                CancelIoEx(self.0.as_raw_handle(), null());
            }
            let _ = self.0.disconnect();
        }
    }
    pub async fn accept(name: &str, pid: u32) -> io::Result<Server> {
        let acl: Vec<_> = "D:P(A;;GA;;;OW)\0".encode_utf16().collect();
        // SAFETY: the owned descriptor lives across creation only. The kernel
        // copies it synchronously. The resulting pipe is never inheritable.
        let server = unsafe {
            let mut sd = null_mut();
            if ConvertStringSecurityDescriptorToSecurityDescriptorW(
                acl.as_ptr(),
                1,
                &mut sd,
                null_mut(),
            ) == 0
            {
                return Err(io::Error::last_os_error());
            }
            let mut attrs = SECURITY_ATTRIBUTES {
                nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
                lpSecurityDescriptor: sd,
                bInheritHandle: 0,
            };
            let result = ServerOptions::new()
                .first_pipe_instance(true)
                .max_instances(1)
                .reject_remote_clients(true)
                .create_with_security_attributes_raw(
                    format!(r"\\.\pipe\{name}"),
                    (&raw mut attrs).cast(),
                );
            LocalFree(sd);
            Server(result?)
        };
        send(b"bound")?;
        server.0.connect().await?;
        let mut actual = 0;
        // SAFETY: the live server owns the handle and actual is writable.
        if unsafe { GetNamedPipeClientProcessId(server.0.as_raw_handle(), &mut actual) } == 0
            || actual != pid
        {
            return Err(invalid());
        }
        Ok(server)
    }
}

async fn serve(mut rx: mpsc::Receiver<Vec<u8>>) -> io::Result<()> {
    let setup = rx.recv().await.ok_or_else(invalid)?;
    if setup.len() != 84 {
        return Err(invalid());
    }
    let pid = u32::from_be_bytes(setup[..4].try_into().unwrap());
    let name = format!(
        "snakepit-{:032x}",
        u128::from_be_bytes(setup[4..20].try_into().unwrap())
    );
    #[cfg(windows)]
    let mut server = pipe::accept(&name, pid).await?;
    #[cfg(windows)]
    let peer = &mut server.0;
    #[cfg(target_os = "linux")]
    let peer = &mut accept(&name, pid).await?;
    relay(peer, &setup[20..], rx).await
}

async fn relay(
    peer: &mut (impl AsyncRead + AsyncWrite + Unpin),
    secrets: &[u8],
    mut rx: mpsc::Receiver<Vec<u8>>,
) -> io::Result<()> {
    let mut proof = [0; 32];
    peer.read_exact(&mut proof).await?;
    if proof != secrets[..32] {
        return Err(invalid());
    }
    peer.write_all(&secrets[32..]).await?;
    send(b"connected")?;
    loop {
        let command = match select(pin!(rx.recv()), pin!(peer.read_u8())).await {
            Either::Left((Some(command), _)) => command,
            Either::Right((Err(e), _)) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(()),
            _ => return Err(invalid()),
        };
        peer.write_u32(command.len() as u32).await?;
        peer.write_all(&command).await?;
        let n = peer.read_u32().await? as usize;
        if !(5..=LIMIT).contains(&n) {
            return Err(invalid());
        }
        let mut result = vec![0; n];
        peer.read_exact(&mut result).await?;
        send(&result)?;
    }
}

fn main() -> io::Result<()> {
    let (tx, rx) = mpsc::channel(1);
    let (stop, closed) = oneshot::channel();
    std::thread::spawn(move || {
        let mut input = io::stdin().lock();
        while let Ok(data) = packet(&mut input) {
            if tx.blocking_send(data).is_err() {
                break;
            }
        }
        let _ = stop.send(());
    });
    tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .build()?
        .block_on(async {
            match select(closed, pin!(serve(rx))).await {
                Either::Left(_) => Ok(()),
                Either::Right((result, _)) => result,
            }
        })
}

#[test]
fn reject_wrong_proof_before_sending_credentials() -> io::Result<()> {
    tokio::runtime::Builder::new_current_thread()
        .build()?
        .block_on(async {
            let (mut peer, mut client) = tokio::io::duplex(64);
            let (_tx, rx) = mpsc::channel(1);
            client.write_all(&[1; 32]).await?;
            let error = relay(&mut peer, &[2; 64], rx).await.unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::InvalidData);
            drop(peer);
            assert_eq!(client.read(&mut [0]).await?, 0);
            Ok(())
        })
}
