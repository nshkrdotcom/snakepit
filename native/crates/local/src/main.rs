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

const FRAME_LIMIT: usize = 8 * 1024 * 1024;
// packet:4 carries the entire inner frame, including its four-byte prefix.
const LIMIT: usize = FRAME_LIMIT + 4;
#[cfg(test)]
const PROGRESS: std::time::Duration = std::time::Duration::from_secs(60);
fn invalid() -> io::Error {
    io::ErrorKind::InvalidData.into()
}

fn packet(input: &mut impl Read) -> io::Result<Vec<u8>> {
    let mut len = [0; 4];
    input.read_exact(&mut len)?;
    let n = u32::from_be_bytes(len) as usize;
    if n == 0 || n > LIMIT + 12 {
        return Err(invalid());
    }
    let mut body = vec![0; n];
    input.read_exact(&mut body)?;
    Ok(body)
}

struct Output {
    data: Vec<u8>,
    done: oneshot::Sender<io::Result<()>>,
}
struct OutputOwner {
    tx: mpsc::Sender<Output>,
}
impl OutputOwner {
    fn spawn(mut writer: impl Write + Send + 'static) -> Self {
        let (tx, mut rx) = mpsc::channel::<Output>(1);
        // The disposable process owns this thread. Never join a blocked writer
        // during shutdown; main exiting closes all process handles.
        std::thread::spawn(move || {
            while let Some(Output { data, done }) = rx.blocking_recv() {
                let result = writer
                    .write_all(&(data.len() as u32).to_be_bytes())
                    .and_then(|_| writer.write_all(&data))
                    .and_then(|_| writer.flush());
                let failed = result.is_err();
                let _ = done.send(result);
                if failed {
                    break;
                }
            }
        });
        Self { tx }
    }
    async fn until(&self, data: Vec<u8>, deadline: tokio::time::Instant) -> io::Result<()> {
        if data.is_empty() || data.len() > LIMIT {
            return Err(invalid());
        }
        tokio::time::timeout_at(deadline, async {
            let (done, receipt) = oneshot::channel();
            self.tx
                .send(Output { data, done })
                .await
                .map_err(|_| invalid())?;
            receipt.await.map_err(|_| invalid())?
        })
        .await
        .map_err(|_| io::Error::from(io::ErrorKind::TimedOut))?
    }
    #[cfg(test)]
    async fn write(&self, data: Vec<u8>) -> io::Result<()> {
        self.until(data, tokio::time::Instant::now() + PROGRESS)
            .await
    }
    async fn peer(
        &self,
        peer: &mut (impl AsyncRead + Unpin),
        data: Vec<u8>,
        end: tokio::time::Instant,
    ) -> io::Result<()> {
        // A serial guest has no unsolicited bytes while the previous reply is
        // being delivered. EOF or extra traffic ends this binding immediately.
        match select(pin!(self.until(data, end)), pin!(peer.read_u8())).await {
            Either::Left((result, _)) => result,
            Either::Right((Err(error), _)) => Err(error),
            Either::Right((Ok(_), _)) => Err(invalid()),
        }
    }
}
fn physical(frame: &[u8]) -> io::Result<()> {
    if !(9..=LIMIT).contains(&frame.len()) {
        return Err(invalid());
    }
    let size = u32::from_be_bytes(frame[..4].try_into().map_err(|_| invalid())?) as usize;
    if !(5..=FRAME_LIMIT).contains(&size) || size + 4 != frame.len() {
        return Err(invalid());
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn prepare(name: &str) -> io::Result<tokio::net::UnixListener> {
    use std::os::{
        linux::net::SocketAddrExt,
        unix::net::{SocketAddr, UnixListener},
    };
    let server = UnixListener::bind_addr(&SocketAddr::from_abstract_name(name)?)?;
    server.set_nonblocking(true)?;
    tokio::net::UnixListener::from_std(server)
}
#[cfg(target_os = "linux")]
async fn accept(
    server: tokio::net::UnixListener,
    pid: u32,
    end: tokio::time::Instant,
) -> io::Result<tokio::net::UnixStream> {
    let (peer, _) = tokio::time::timeout_at(end, server.accept())
        .await
        .map_err(|_| io::Error::from(io::ErrorKind::TimedOut))??;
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
    pub fn prepare(name: &str) -> io::Result<Server> {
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
        Ok(server)
    }
    pub async fn accept(server: Server, pid: u32, end: tokio::time::Instant) -> io::Result<Server> {
        tokio::time::timeout_at(end, server.0.connect())
            .await
            .map_err(|_| io::Error::from(io::ErrorKind::TimedOut))??;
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

async fn serve(mut rx: mpsc::Receiver<Vec<u8>>, output: OutputOwner) -> io::Result<()> {
    let origin = tokio::time::Instant::now();
    let setup = tokio::time::timeout_at(origin + std::time::Duration::from_secs(10), rx.recv())
        .await
        .map_err(|_| io::Error::from(io::ErrorKind::TimedOut))?
        .ok_or_else(invalid)?;
    if setup.len() != 88 || &setup[..4] != b"PREP" || setup[8..24].iter().all(|b| *b == 0) {
        return Err(invalid());
    }
    let budget = u32::from_be_bytes(setup[4..8].try_into().map_err(|_| invalid())?);
    if budget == 0 || budget > 10000 {
        return Err(invalid());
    }
    let end = origin + std::time::Duration::from_millis(budget.into());
    let name = format!(
        "snakepit-{:032x}",
        u128::from_be_bytes(setup[8..24].try_into().map_err(|_| invalid())?)
    );
    #[cfg(windows)]
    let server = pipe::prepare(&name)?;
    #[cfg(target_os = "linux")]
    let server = prepare(&name)?;
    output.until(b"bound".to_vec(), end).await?;
    let binding = tokio::time::timeout_at(end, rx.recv())
        .await
        .map_err(|_| io::Error::from(io::ErrorKind::TimedOut))?
        .ok_or_else(invalid)?;
    if binding.len() != 8 || &binding[..4] != b"BIND" {
        return Err(invalid());
    }
    let pid = u32::from_be_bytes(binding[4..].try_into().map_err(|_| invalid())?);
    if pid == 0 {
        return Err(invalid());
    }
    #[cfg(windows)]
    let mut server = pipe::accept(server, pid, end).await?;
    #[cfg(windows)]
    let peer = &mut server.0;
    #[cfg(target_os = "linux")]
    let peer = &mut accept(server, pid, end).await?;
    relay(peer, &setup[24..], rx, &output, end).await
}

async fn relay(
    peer: &mut (impl AsyncRead + AsyncWrite + Unpin),
    secrets: &[u8],
    mut rx: mpsc::Receiver<Vec<u8>>,
    output: &OutputOwner,
    setup_end: tokio::time::Instant,
) -> io::Result<()> {
    if secrets.len() != 64 {
        return Err(invalid());
    }
    tokio::time::timeout_at(setup_end, async {
        let mut proof = [0; 32];
        peer.read_exact(&mut proof).await?;
        if proof != secrets[..32] {
            return Err(invalid());
        }
        peer.write_all(&secrets[32..]).await
    })
    .await
    .map_err(|_| io::Error::from(io::ErrorKind::TimedOut))??;
    output.peer(peer, b"connected".to_vec(), setup_end).await?;
    loop {
        let command = match select(pin!(rx.recv()), pin!(peer.read_u8())).await {
            Either::Left((Some(command), _)) => command,
            Either::Right((Err(e), _)) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(()),
            _ => return Err(invalid()),
        };
        if command.len() < 21 || &command[..4] != b"SEND" {
            return Err(invalid());
        }
        let budget = u32::from_be_bytes(command[4..8].try_into().map_err(|_| invalid())?);
        if budget == 0 || budget > 86400000 {
            return Err(invalid());
        }
        let maximum =
            u32::from_be_bytes(command[8..12].try_into().map_err(|_| invalid())?) as usize;
        if !(5..=FRAME_LIMIT).contains(&maximum) {
            return Err(invalid());
        }
        let end = tokio::time::Instant::now() + std::time::Duration::from_millis(budget.into());
        let command = &command[12..];
        physical(command)?;
        if command.len() > maximum + 4 {
            return Err(invalid());
        }
        tokio::time::timeout_at(end, peer.write_all(command))
            .await
            .map_err(|_| io::Error::from(io::ErrorKind::TimedOut))??;
        // The controller retains the original invocation deadline. A foreign
        // call may legitimately outlast the output progress budget. Controller
        // EOF is selected outside this entire future, including a partial read.
        let mut prefix = [0; 4];
        tokio::time::timeout_at(end, peer.read_exact(&mut prefix))
            .await
            .map_err(|_| io::Error::from(io::ErrorKind::TimedOut))??;
        let n = u32::from_be_bytes(prefix) as usize;
        // The controller selects this numeric phase bound before SEND. A
        // prefix above the original bound closes without allocating its body.
        if !(5..=maximum).contains(&n) {
            return Err(invalid());
        }
        let mut result = vec![0; n + 4];
        result[..4].copy_from_slice(&prefix);
        tokio::time::timeout_at(end, peer.read_exact(&mut result[4..]))
            .await
            .map_err(|_| io::Error::from(io::ErrorKind::TimedOut))??;
        output.until(result, end).await?;
    }
}

async fn controlled(
    closed: oneshot::Receiver<()>,
    work: impl std::future::Future<Output = io::Result<()>>,
) -> io::Result<()> {
    match select(closed, pin!(work)).await {
        Either::Left(_) => Ok(()),
        Either::Right((result, _)) => result,
    }
}

fn main() -> io::Result<()> {
    let (tx, rx) = mpsc::channel(1);
    let (stop, closed) = oneshot::channel();
    std::thread::spawn(move || {
        let mut input = io::stdin().lock();
        while let Ok(data) = packet(&mut input) {
            // The one protected STOP bypasses the ordinary one-slot SEND
            // queue and cancels prepare/accept/read/write/output together.
            // The controller retains this exact process until exit_status.
            if data == b"STOP" {
                break;
            }
            // A serial controller cannot have more than one queued packet.
            // Refuse excess traffic instead of blocking EOF observation on a
            // channel send while an output owner is stalled.
            if tx.try_send(data).is_err() {
                break;
            }
        }
        let _ = stop.send(());
    });
    let output = OutputOwner::spawn(io::stdout());
    tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .enable_time()
        .build()?
        .block_on(controlled(closed, serve(rx, output)))
}

#[cfg(test)]
mod tests;
