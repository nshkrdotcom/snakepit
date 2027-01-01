//! Nondefault causal observation only; no route, authentication or time choice.
//! Compiled solely under --cfg snakepit_qualification, recorded by the fixture.
use crate::deadline_io::{write_all, DeadlineIo, Pipe};
use std::{fs::File, io, time::Instant};

pub(crate) fn listener_bound(port: u16, end: Instant) -> io::Result<()> {
    let locator =
        std::env::var("SNAKEPIT_QUALIFICATION_READY").map_err(|_| io::ErrorKind::InvalidInput)?;
    std::env::remove_var("SNAKEPIT_QUALIFICATION_READY");
    let number: usize = locator.parse().map_err(|_| io::ErrorKind::InvalidInput)?;
    if number.to_string() != locator || port == 0 {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    #[cfg(target_os = "linux")]
    let writer = {
        use std::os::fd::FromRawFd;
        if number < 3 || number > i32::MAX as usize {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        // SAFETY: the fixture transferred this exact one-use descriptor. Pipe
        // clears inheritance before the bounded write and owns its close.
        unsafe { File::from_raw_fd(number as i32) }
    };
    #[cfg(windows)]
    let writer = {
        use std::os::windows::io::FromRawHandle;
        if number == 0 || number == usize::MAX {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        // SAFETY: the fixture transferred one owned handle, not an integer PID.
        unsafe { File::from_raw_handle(number as _) }
    };
    let reader = File::open(if cfg!(windows) { "NUL" } else { "/dev/null" })?;
    let mut pipe = Pipe::new(reader, Some(writer), end)?;
    let bytes = [b'P', b'R', b'D', b'Y', (port >> 8) as u8, port as u8];
    let observed = write_all(&mut pipe, &bytes, end);
    // A blocked synchronous Windows observation retains its exact worker/files
    // until cancellation actually completes and joins. No ready event is forged.
    let retired = pipe.retire(end);
    observed.and(retired)
}
