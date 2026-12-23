//! Private protocol handles for a serial guest. Called once before workload code.
use std::{fs::File, io};

fn isolate() -> io::Result<(File, File)> {
    #[cfg(unix)]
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
    // SAFETY: static terminated name, no create flag. Replace only inherited
    // descriptors at process startup. The duplicates above own distinct handles.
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
                if raw == -1 || raw == -2 || raw == 0 {
                    return Err(io::ErrorKind::InvalidInput.into());
                }
                if SetStdHandle(name, raw as _) == 0 {
                    return Err(io::Error::last_os_error());
                }
            }
        }
    }
    Ok(pipes)
}

pub(super) fn open() -> io::Result<(File, File, Vec<u8>)> {
    use std::io::{Read, Write};
    let (mut input, output) = isolate()?;
    let mut head = [0; 4];
    input.read_exact(&mut head)?;
    if &head != b"PITL" {
        return Ok((input, output, head.to_vec()));
    }
    let mut bootstrap = [0; 80];
    input.read_exact(&mut bootstrap)?;
    let name = format!(
        "snakepit-{:032x}",
        u128::from_be_bytes(bootstrap[..16].try_into().unwrap())
    );
    #[cfg(target_os = "linux")]
    let mut peer = {
        use std::os::{
            fd::OwnedFd,
            linux::net::SocketAddrExt,
            unix::net::{SocketAddr, UnixStream},
        };
        let socket = UnixStream::connect_addr(&SocketAddr::from_abstract_name(name)?)?;
        File::from(OwnedFd::from(socket))
    };
    #[cfg(windows)]
    let mut peer = {
        use std::os::windows::fs::OpenOptionsExt;
        File::options()
            .read(true)
            .write(true)
            .security_qos_flags(0x100000)
            .open(format!(r"\\.\pipe\{name}"))?
    };
    peer.write_all(&bootstrap[16..48])?;
    let mut proof = [0; 32];
    peer.read_exact(&mut proof)?;
    if proof != bootstrap[48..] {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    Ok((peer.try_clone()?, peer, Vec::new()))
}
