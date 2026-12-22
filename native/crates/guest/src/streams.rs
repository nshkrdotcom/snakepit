//! Private protocol handles for a serial guest. Called once before workload code.
use std::{fs::File, io};

pub(super) fn isolate() -> io::Result<(File, File)> {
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
                if SetStdHandle(name, libc::get_osfhandle(descriptor) as _) == 0 {
                    return Err(io::Error::last_os_error());
                }
            }
        }
    }
    Ok(pipes)
}
