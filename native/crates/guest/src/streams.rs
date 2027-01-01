//! Protected one-shot bootstrap and private protocol descriptors.
use crate::{
    deadline_io::{read_exact, write_all, DeadlineIo, Pipe},
    Route, TransportConfig,
};
use serde_json::Value;
use std::{fs::File, io, time::Instant};

fn invalid() -> io::Error {
    io::ErrorKind::InvalidInput.into()
}
fn isolate() -> io::Result<(File, File)> {
    #[cfg(target_os = "linux")]
    let pipes = {
        use std::os::fd::AsFd;
        (
            File::from(io::stdin().as_fd().try_clone_to_owned()?),
            File::from(io::stdout().as_fd().try_clone_to_owned()?),
        )
    };
    #[cfg(windows)]
    let pipes = {
        use std::os::windows::io::AsHandle;
        (
            File::from(io::stdin().as_handle().try_clone_to_owned()?),
            File::from(io::stdout().as_handle().try_clone_to_owned()?),
        )
    };
    let null = if cfg!(windows) { c"NUL" } else { c"/dev/null" };
    // SAFETY: these are startup-only standard-descriptor replacements. The
    // protocol duplicates remain independently owned and non-inheritable.
    unsafe {
        let fd = libc::open(null.as_ptr(), libc::O_RDONLY);
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let ok = libc::dup2(fd, 0) >= 0 && libc::dup2(2, 1) >= 0;
        libc::close(fd);
        if !ok {
            return Err(io::Error::last_os_error());
        }
        #[cfg(windows)]
        {
            use windows_sys::Win32::System::Console::{
                SetStdHandle, STD_INPUT_HANDLE, STD_OUTPUT_HANDLE,
            };
            for (name, descriptor) in [(STD_INPUT_HANDLE, 0), (STD_OUTPUT_HANDLE, 1)] {
                let raw = libc::get_osfhandle(descriptor);
                if raw <= 0 || SetStdHandle(name, raw as _) == 0 {
                    return Err(io::Error::last_os_error());
                }
            }
        }
    }
    Ok(pipes)
}
fn inherited() -> io::Result<File> {
    let name = if cfg!(windows) {
        "SUB_BOOTSTRAP_HANDLE"
    } else {
        "SUB_BOOTSTRAP_FD"
    };
    let value = std::env::var(name).map_err(|_| invalid())?;
    std::env::remove_var(name);
    let number: usize = value.parse().map_err(|_| invalid())?;
    if number.to_string() != value {
        return Err(invalid());
    }
    #[cfg(target_os = "linux")]
    {
        use std::os::fd::FromRawFd;
        if number < 3 || number > i32::MAX as usize {
            return Err(invalid());
        }
        // SAFETY: Sub transferred exclusive child ownership via its reserved
        // locator. Clear inheritance before reading or constructing foreign code.
        unsafe {
            if libc::fcntl(number as i32, libc::F_SETFD, libc::FD_CLOEXEC) < 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(File::from_raw_fd(number as i32))
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::io::FromRawHandle;
        use windows_sys::Win32::Foundation::{SetHandleInformation, HANDLE_FLAG_INHERIT};
        if number == 0 || number == usize::MAX {
            return Err(invalid());
        }
        // SAFETY: exact child-owned handle transferred by env_handle.
        unsafe {
            if SetHandleInformation(number as _, HANDLE_FLAG_INHERIT, 0) == 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(File::from_raw_handle(number as _))
        }
    }
}
fn hex<const N: usize>(v: &Value) -> io::Result<[u8; N]> {
    let s = v.as_str().ok_or_else(invalid)?;
    if s.len() != N * 2
        || !s
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        return Err(invalid());
    }
    let mut result = [0; N];
    for (i, pair) in s.as_bytes().as_chunks::<2>().0.iter().enumerate() {
        result[i] = u8::from_str_radix(std::str::from_utf8(pair).map_err(|_| invalid())?, 16)
            .map_err(|_| invalid())?;
    }
    Ok(result)
}
struct Bootstrap {
    client: String,
    secret: [u8; 32],
    local: Option<[u8; 80]>,
    carrier: Option<(String, u16)>,
}
fn bootstrap(pipe: &mut Pipe, end: Instant) -> io::Result<Bootstrap> {
    let mut prefix = [0; 4];
    read_exact(pipe, &mut prefix, end)?;
    let len = u32::from_be_bytes(prefix) as usize;
    if len > 4096 {
        return Err(invalid());
    }
    let mut blob = vec![0; len];
    read_exact(pipe, &mut blob, end)?;
    if pipe.read(&mut [0; 1], end)? != 0 {
        return Err(invalid());
    }
    let v: Value = serde_json::from_slice(&blob).map_err(|_| invalid())?;
    if serde_json::to_vec(&v).map_err(|_| invalid())? != blob
        || !v.as_object().is_some_and(|m| {
            m.len() == 5
                && [
                    "version",
                    "client_id",
                    "launch_secret",
                    "local_bootstrap",
                    "carrier",
                ]
                .iter()
                .all(|k| m.contains_key(*k))
        })
        || v["version"].as_u64() != Some(1)
    {
        return Err(invalid());
    }
    let client = hex::<16>(&v["client_id"])?;
    if client == [0; 16] {
        return Err(invalid());
    }
    let local = if v["local_bootstrap"].is_null() {
        None
    } else {
        Some(hex::<80>(&v["local_bootstrap"])?)
    };
    let carrier = if v["carrier"].is_null() {
        None
    } else {
        let c = &v["carrier"];
        if !c.as_object().is_some_and(|m| {
            m.len() == 4
                && ["kind", "role", "endpoint_host", "port"]
                    .iter()
                    .all(|k| m.contains_key(*k))
        }) || c["kind"] != "tls"
            || c["role"] != "dial"
        {
            return Err(invalid());
        }
        let host = c["endpoint_host"].as_str().ok_or_else(invalid)?.to_owned();
        let port = c["port"]
            .as_u64()
            .filter(|n| *n > 0 && *n <= 65535)
            .ok_or_else(invalid)? as u16;
        Some((host, port))
    };
    Ok(Bootstrap {
        client: v["client_id"].as_str().ok_or_else(invalid)?.into(),
        secret: hex::<32>(&v["launch_secret"])?,
        local,
        carrier,
    })
}

pub(crate) struct Opened {
    pub io: Box<dyn DeadlineIo>,
    pub client: Option<String>,
    pub secret: Option<[u8; 32]>,
}
pub(crate) fn open(config: &TransportConfig, end: Instant) -> io::Result<Opened> {
    let mut initial = if config.bootstrap {
        Some(Pipe::new(inherited()?, None, end)?)
    } else {
        None
    };
    let mut carrier = None;
    let (mut client, mut secret, mut local) = (
        config.expected_client_id.clone(),
        config.launch_secret,
        config.local_bootstrap,
    );
    if let Some(pipe) = initial.as_mut() {
        let record = bootstrap(pipe, end)?;
        client = Some(record.client);
        secret = Some(record.secret);
        local = record.local;
        carrier = record.carrier;
    }
    let io: Box<dyn DeadlineIo> = match &config.route {
        Route::Managed => {
            if carrier.is_some() {
                return Err(invalid());
            }
            let (r, w) = isolate()?;
            if let Some(mut p) = initial.take() {
                p.replace(r, Some(w), end)?;
                Box::new(p)
            } else {
                Box::new(Pipe::new(r, Some(w), end)?)
            }
        }
        Route::Local => {
            if carrier.is_some() {
                return Err(invalid());
            }
            let bytes = local.ok_or_else(invalid)?;
            let peer = local_connect(&bytes, end)?;
            let writer = peer.try_clone()?;
            let mut pipe = if let Some(mut p) = initial.take() {
                p.replace(peer, Some(writer), end)?;
                p
            } else {
                Pipe::new(peer, Some(writer), end)?
            };
            write_all(&mut pipe, &bytes[16..48], end)?;
            let mut proof = [0; 32];
            read_exact(&mut pipe, &mut proof, end)?;
            use hmac::{Hmac, Mac};
            use sha2::Sha256;
            // Constant-time equality via the standard HMAC verification path.
            let mac = Hmac::<Sha256>::new_from_slice(&proof).map_err(|_| invalid())?;
            let expected = Hmac::<Sha256>::new_from_slice(&bytes[48..]).map_err(|_| invalid())?;
            mac.verify_slice(&expected.finalize().into_bytes())
                .map_err(|_| io::ErrorKind::PermissionDenied)?;
            Box::new(pipe)
        }
        #[cfg(feature = "tls")]
        Route::Tls(tls) => {
            if let Some(mut p) = initial.take() {
                p.retire(end)?;
            }
            let mut tls = tls.clone();
            if let Some((host, port)) = carrier.take() {
                tls.address = host;
                tls.port = port;
            }
            Box::new(crate::tls::Tls::dial(&tls, end)?)
        }
    };
    Ok(Opened { io, client, secret })
}
#[cfg(target_os = "linux")]
fn local_connect(bootstrap: &[u8; 80], end: Instant) -> io::Result<File> {
    use std::os::fd::{AsRawFd, FromRawFd};
    let name = format!(
        "snakepit-{:032x}",
        u128::from_be_bytes(bootstrap[..16].try_into().map_err(|_| invalid())?)
    );
    // SAFETY: all sockaddr fields initialized; abstract address length includes
    // its leading NUL. socket ownership is immediately installed in File.
    unsafe {
        let fd = libc::socket(
            libc::AF_UNIX,
            libc::SOCK_STREAM | libc::SOCK_CLOEXEC | libc::SOCK_NONBLOCK,
            0,
        );
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let file = File::from_raw_fd(fd);
        let mut addr: libc::sockaddr_un = std::mem::zeroed();
        addr.sun_family = libc::AF_UNIX as _;
        for (i, b) in name.bytes().enumerate() {
            addr.sun_path[i + 1] = b as _;
        }
        let len =
            (std::mem::offset_of!(libc::sockaddr_un, sun_path) + 1 + name.len()) as libc::socklen_t;
        if libc::connect(fd, (&addr as *const libc::sockaddr_un).cast(), len) < 0 {
            let error = io::Error::last_os_error();
            if error.raw_os_error() != Some(libc::EINPROGRESS) {
                return Err(error);
            }
            crate::deadline_io::wait(file.as_raw_fd(), libc::POLLOUT, end)?;
            let mut error = 0;
            let mut len = std::mem::size_of_val(&error) as libc::socklen_t;
            if libc::getsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_ERROR,
                (&mut error as *mut i32).cast(),
                &mut len,
            ) < 0
            {
                return Err(io::Error::last_os_error());
            }
            if error != 0 {
                return Err(io::Error::from_raw_os_error(error));
            }
        }
        Ok(file)
    }
}
#[cfg(windows)]
fn local_connect(bootstrap: &[u8; 80], _end: Instant) -> io::Result<File> {
    use std::os::windows::fs::OpenOptionsExt;
    let name = format!(
        "snakepit-{:032x}",
        u128::from_be_bytes(bootstrap[..16].try_into().map_err(|_| invalid())?)
    );
    // CreateFile opens only this pre-created pipe; no WaitNamedPipe retry loop.
    File::options()
        .read(true)
        .write(true)
        .security_qos_flags(0x100000)
        .open(format!(r"\\.\pipe\{name}"))
}
