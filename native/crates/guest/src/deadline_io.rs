//! Private concrete I/O ownership. One absolute end survives partial progress.
use std::{
    io::{self, Read, Write},
    time::{Duration, Instant},
};

pub(crate) fn remaining(end: Instant) -> io::Result<Duration> {
    end.checked_duration_since(Instant::now())
        .filter(|d| !d.is_zero())
        .ok_or_else(|| io::Error::new(io::ErrorKind::TimedOut, "absolute phase deadline"))
}
pub(crate) trait DeadlineIo {
    fn read(&mut self, bytes: &mut [u8], end: Instant) -> io::Result<usize>;
    fn write(&mut self, bytes: &[u8], end: Instant) -> io::Result<usize>;
    fn retire(&mut self, end: Instant) -> io::Result<()>;
}
pub(crate) fn read_exact(
    io: &mut dyn DeadlineIo,
    mut buf: &mut [u8],
    end: Instant,
) -> io::Result<()> {
    while !buf.is_empty() {
        remaining(end)?;
        let n = io.read(buf, end)?;
        if n == 0 {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        buf = &mut buf[n..];
    }
    Ok(())
}
pub(crate) fn write_all(io: &mut dyn DeadlineIo, mut buf: &[u8], end: Instant) -> io::Result<()> {
    while !buf.is_empty() {
        remaining(end)?;
        let n = io.write(buf, end)?;
        if n == 0 {
            return Err(io::ErrorKind::WriteZero.into());
        }
        buf = &buf[n..];
    }
    Ok(())
}

#[cfg(target_os = "linux")]
pub(crate) struct Pipe {
    read: Option<std::fs::File>,
    write: Option<std::fs::File>,
}
#[cfg(target_os = "linux")]
impl Pipe {
    pub(crate) fn new(
        read: std::fs::File,
        write: Option<std::fs::File>,
        end: Instant,
    ) -> io::Result<Self> {
        remaining(end)?;
        use std::os::fd::AsRawFd;
        for file in std::iter::once(&read).chain(write.iter()) {
            let fd = file.as_raw_fd();
            // SAFETY: fd is live and owned throughout this operation.
            unsafe {
                let flags = libc::fcntl(fd, libc::F_GETFL);
                if flags < 0
                    || libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) < 0
                    || libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) < 0
                {
                    return Err(io::Error::last_os_error());
                }
            }
        }
        Ok(Self {
            read: Some(read),
            write,
        })
    }
    pub(crate) fn replace(
        &mut self,
        read: std::fs::File,
        write: Option<std::fs::File>,
        end: Instant,
    ) -> io::Result<()> {
        remaining(end)?;
        *self = Self::new(read, write, end)?;
        Ok(())
    }
}
#[cfg(target_os = "linux")]
pub(crate) fn wait(fd: std::os::fd::RawFd, events: i16, end: Instant) -> io::Result<()> {
    loop {
        let timeout = remaining(end)?
            .as_millis()
            .saturating_add(1)
            .min(i32::MAX as u128) as i32;
        let mut poll = libc::pollfd {
            fd,
            events,
            revents: 0,
        };
        // SAFETY: poll points to exactly one initialized pollfd for the call.
        let n = unsafe { libc::poll(&mut poll, 1, timeout) };
        if n > 0 {
            return Ok(());
        }
        if n < 0 {
            let e = io::Error::last_os_error();
            if e.kind() != io::ErrorKind::Interrupted {
                return Err(e);
            }
        }
    }
}
#[cfg(target_os = "linux")]
impl DeadlineIo for Pipe {
    fn read(&mut self, bytes: &mut [u8], end: Instant) -> io::Result<usize> {
        use std::os::fd::AsRawFd;
        let file = self.read.as_mut().ok_or(io::ErrorKind::BrokenPipe)?;
        loop {
            remaining(end)?;
            match file.read(bytes) {
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    wait(file.as_raw_fd(), libc::POLLIN, end)?
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                result => return result,
            }
        }
    }
    fn write(&mut self, bytes: &[u8], end: Instant) -> io::Result<usize> {
        use std::os::fd::AsRawFd;
        let file = self.write.as_mut().ok_or(io::ErrorKind::BrokenPipe)?;
        loop {
            remaining(end)?;
            match file.write(bytes) {
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    wait(file.as_raw_fd(), libc::POLLOUT, end)?
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                result => return result,
            }
        }
    }
    fn retire(&mut self, _end: Instant) -> io::Result<()> {
        self.read.take();
        self.write.take();
        Ok(())
    }
}

#[cfg(windows)]
mod win {
    use super::*;
    use std::{
        fs::File,
        sync::{
            atomic::{AtomicBool, Ordering},
            mpsc::{self, Receiver, SyncSender},
            Arc,
        },
        thread::{self, JoinHandle},
    };
    use windows_sys::Win32::{
        Foundation::CloseHandle,
        System::{
            Threading::{GetCurrentThreadId, OpenThread, THREAD_SYNCHRONIZE, THREAD_TERMINATE},
            IO::CancelSynchronousIo,
        },
    };
    enum Command {
        Read(u64, Vec<u8>),
        Write(u64, Vec<u8>),
        Replace(u64, File, Option<File>),
        Close,
    }
    struct Completion {
        generation: u64,
        buffer: Vec<u8>,
        result: io::Result<usize>,
    }
    #[cfg(test)]
    struct Hooks {
        entering: SyncSender<u64>,
        before: Option<Receiver<()>>,
        returned: SyncSender<()>,
        after: Receiver<()>,
        cancelled: SyncSender<(i32, u32)>,
        startup: Option<(SyncSender<()>, Receiver<()>)>,
    }
    pub(crate) struct Pipe {
        commands: SyncSender<Command>,
        completions: Receiver<Completion>,
        join: Option<JoinHandle<()>>,
        thread_handle: usize,
        retired: Arc<AtomicBool>,
        generation: u64,
        #[cfg(test)]
        cancelled: Option<SyncSender<(i32, u32)>>,
    }
    impl Pipe {
        pub(crate) fn new(read: File, write: Option<File>, end: Instant) -> io::Result<Self> {
            #[cfg(test)]
            {
                Self::start(read, write, end, None)
            }
            #[cfg(not(test))]
            {
                Self::start(read, write, end)
            }
        }
        fn normalize(read: &File, write: Option<&File>) -> io::Result<()> {
            use std::os::windows::io::AsRawHandle;
            use windows_sys::Win32::Foundation::{SetHandleInformation, HANDLE_FLAG_INHERIT};
            for file in std::iter::once(read).chain(write) {
                // SAFETY: exact owned file handles are live; no descendant may
                // inherit these private protocol or fixture-observer endpoints.
                if unsafe {
                    SetHandleInformation(file.as_raw_handle() as _, HANDLE_FLAG_INHERIT, 0)
                } == 0
                {
                    return Err(io::Error::last_os_error());
                }
            }
            Ok(())
        }
        fn start(
            read: File,
            write: Option<File>,
            end: Instant,
            #[cfg(test)] hooks: Option<Hooks>,
        ) -> io::Result<Self> {
            remaining(end)?;
            Self::normalize(&read, write.as_ref())?;
            #[cfg(test)]
            let cancelled = hooks.as_ref().map(|h| h.cancelled.clone());
            let (tx, rx) = mpsc::sync_channel(1);
            let (done, result) = mpsc::sync_channel(1);
            let (started, ready) = mpsc::sync_channel(1);
            let retired = Arc::new(AtomicBool::new(false));
            let stop = Arc::clone(&retired);
            let join = thread::Builder::new()
                .name("snakepit-pipe-io".into())
                .spawn(move || {
                    #[cfg(test)]
                    if let Some((entered, release)) =
                        hooks.as_ref().and_then(|h| h.startup.as_ref())
                    {
                        let _ = entered.send(());
                        let _ = release.recv();
                    }
                    // SAFETY: the handle names this exact live worker thread. It is
                    // retained by the driver until actual join, never a reused ID.
                    let handle = unsafe {
                        OpenThread(
                            THREAD_TERMINATE | THREAD_SYNCHRONIZE,
                            0,
                            GetCurrentThreadId(),
                        )
                    };
                    let _ = started.send(handle as usize);
                    let (mut read, mut write) = (read, write);
                    if handle.is_null() {
                        return;
                    }
                    while let Ok(cmd) = rx.recv() {
                        if stop.load(Ordering::Acquire) {
                            break;
                        }
                        let (generation, mut buffer, is_write) = match cmd {
                            Command::Read(g, b) => (g, b, false),
                            Command::Write(g, b) => (g, b, true),
                            Command::Replace(g, r, w) => {
                                read = r;
                                write = w;
                                if done
                                    .send(Completion {
                                        generation: g,
                                        buffer: Vec::new(),
                                        result: Ok(0),
                                    })
                                    .is_err()
                                {
                                    break;
                                }
                                continue;
                            }
                            Command::Close => break,
                        };
                        // If cancellation races the gap between this check and OS
                        // syscall entry, CancelSynchronousIo may find no operation.
                        // The driver still retains and joins this exact worker.
                        let permitted = !stop.load(Ordering::Acquire);
                        #[cfg(test)]
                        if let Some(h) = hooks.as_ref() {
                            let _ = h.entering.send(generation);
                            if let Some(before) = h.before.as_ref() {
                                let _ = before.recv();
                            }
                        }
                        let result = if !permitted {
                            Err(io::ErrorKind::TimedOut.into())
                        } else if is_write {
                            write
                                .as_mut()
                                .ok_or_else(|| io::Error::from(io::ErrorKind::BrokenPipe))
                                .and_then(|f| f.write(&buffer))
                        } else {
                            read.read(&mut buffer)
                        };
                        #[cfg(test)]
                        if let Some(h) = hooks.as_ref() {
                            let _ = h.returned.send(());
                            let _ = h.after.recv();
                        }
                        if done
                            .send(Completion {
                                generation,
                                buffer,
                                result,
                            })
                            .is_err()
                            || stop.load(Ordering::Acquire)
                        {
                            break;
                        }
                    }
                    // Only the worker drops/ closes these files after its syscall.
                    drop(read);
                    drop(write);
                })?;
            let mut state = Self {
                commands: tx,
                completions: result,
                join: Some(join),
                thread_handle: 0,
                retired,
                generation: 0,
                #[cfg(test)]
                cancelled,
            };
            match ready.recv_timeout(
                end.checked_duration_since(Instant::now())
                    .unwrap_or_default(),
            ) {
                Ok(handle) if handle != 0 && Instant::now() < end => state.thread_handle = handle,
                observed => {
                    // Deadline closes startup admission before any command can
                    // run. Keep the exact join and the readiness receiver so a
                    // late OpenThread result remains owned, never detached.
                    state.retired.store(true, Ordering::Release);
                    if let Ok(handle) = observed {
                        state.thread_handle = handle;
                    }
                    #[cfg(test)]
                    if let Some(notify) = state.cancelled.as_ref() {
                        let _ = notify.send((0, 0));
                    }
                    let joined = state.finish();
                    if let Ok(handle) = ready.try_recv() {
                        // SAFETY: readiness owns this one late OpenThread
                        // result, and finish has observed actual worker join.
                        if handle != 0 {
                            unsafe {
                                CloseHandle(handle as _);
                            }
                        }
                    }
                    joined?;
                    return Err(io::ErrorKind::TimedOut.into());
                }
            }
            Ok(state)
        }
        pub(crate) fn replace(
            &mut self,
            read: File,
            write: Option<File>,
            end: Instant,
        ) -> io::Result<()> {
            remaining(end)?;
            if self.retired.load(Ordering::Acquire) {
                return Err(io::ErrorKind::BrokenPipe.into());
            }
            Self::normalize(&read, write.as_ref())?;
            self.generation = self.generation.checked_add(1).ok_or(io::ErrorKind::Other)?;
            self.commands
                .try_send(Command::Replace(self.generation, read, write))
                .map_err(|_| io::ErrorKind::BrokenPipe)?;
            self.completion(end)?.result.map(|_| ())
        }
        fn operation(&mut self, buf: Vec<u8>, write: bool, end: Instant) -> io::Result<Completion> {
            remaining(end)?;
            if self.retired.load(Ordering::Acquire) {
                return Err(io::ErrorKind::BrokenPipe.into());
            }
            self.generation = self.generation.checked_add(1).ok_or(io::ErrorKind::Other)?;
            let cmd = if write {
                Command::Write(self.generation, buf)
            } else {
                Command::Read(self.generation, buf)
            };
            self.commands
                .try_send(cmd)
                .map_err(|_| io::ErrorKind::BrokenPipe)?;
            self.completion(end)
        }
        fn completion(&mut self, end: Instant) -> io::Result<Completion> {
            match self.completions.recv_timeout(
                end.checked_duration_since(Instant::now())
                    .unwrap_or_default(),
            ) {
                Ok(result) => self.accept_completion(result, end),
                Err(_) => {
                    self.retired.store(true, Ordering::Release);
                    // SAFETY: exact worker handle remains live until finish.
                    let accepted = unsafe { CancelSynchronousIo(self.thread_handle as _) };
                    #[cfg(test)]
                    if let Some(notify) = self.cancelled.as_ref() {
                        let error = if accepted == 0 {
                            unsafe { windows_sys::Win32::Foundation::GetLastError() }
                        } else {
                            0
                        };
                        let _ = notify.send((accepted, error));
                    }
                    #[cfg(not(test))]
                    let _ = accepted;
                    // Cancellation acceptance/ERROR_NOT_FOUND/deadline are not
                    // retirement. A noncompleting OS call keeps this join and
                    // all its resources unresolved; no new command is admitted.
                    self.finish()?;
                    Err(io::ErrorKind::TimedOut.into())
                }
            }
        }
        fn accept_completion(
            &mut self,
            result: Completion,
            end: Instant,
        ) -> io::Result<Completion> {
            let invalid = if result.generation != self.generation {
                Some(io::ErrorKind::InvalidData)
            } else if remaining(end).is_err() {
                Some(io::ErrorKind::TimedOut)
            } else {
                None
            };
            if let Some(error) = invalid {
                // A queued completion observed after the original end cannot
                // reopen admission. Its exact worker still owns the files
                // until Close and actual join, even though this syscall ended.
                self.finish()?;
                Err(error.into())
            } else {
                Ok(result)
            }
        }
        fn finish(&mut self) -> io::Result<()> {
            self.retired.store(true, Ordering::Release);
            let _ = self.commands.try_send(Command::Close);
            let joined = if let Some(join) = self.join.take() {
                join.join()
                    .map_err(|_| io::Error::from(io::ErrorKind::Other))
            } else {
                Ok(())
            };
            if self.thread_handle != 0 {
                // SAFETY: worker joined; this retained handle is owned once.
                unsafe {
                    CloseHandle(self.thread_handle as _);
                }
                self.thread_handle = 0;
            }
            joined
        }
    }
    impl DeadlineIo for Pipe {
        fn read(&mut self, bytes: &mut [u8], end: Instant) -> io::Result<usize> {
            if bytes.len() > snakepit_wire::CAP + 4 {
                return Err(io::ErrorKind::InvalidInput.into());
            }
            let result = self.operation(vec![0; bytes.len()], false, end)?;
            let n = result.result?;
            bytes[..n].copy_from_slice(&result.buffer[..n]);
            Ok(n)
        }
        fn write(&mut self, bytes: &[u8], end: Instant) -> io::Result<usize> {
            if bytes.len() > snakepit_wire::CAP + 4 {
                return Err(io::ErrorKind::InvalidInput.into());
            }
            self.operation(bytes.to_vec(), true, end)?.result
        }
        fn retire(&mut self, _end: Instant) -> io::Result<()> {
            self.finish()
        }
    }
    impl Drop for Pipe {
        fn drop(&mut self) {
            let _ = self.finish();
        }
    }
    #[cfg(test)]
    mod tests {
        use super::*;
        use std::os::windows::io::{AsRawHandle, FromRawHandle};
        use windows_sys::Win32::{
            Foundation::{
                GetHandleInformation, SetHandleInformation, ERROR_NOT_FOUND, HANDLE_FLAG_INHERIT,
            },
            System::Pipes::CreatePipe,
        };
        fn pair() -> (File, File) {
            let (mut read, mut write) = (std::ptr::null_mut(), std::ptr::null_mut());
            assert_ne!(
                unsafe { CreatePipe(&mut read, &mut write, std::ptr::null(), 4096) },
                0
            );
            unsafe { (File::from_raw_handle(read), File::from_raw_handle(write)) }
        }
        fn live(handle: usize) -> bool {
            let mut flags = 0;
            (unsafe { GetHandleInformation(handle as _, &mut flags) }) != 0
        }
        fn cancellation_history(before_entry: bool) {
            let (reader, mut writer) = pair();
            let raw = reader.as_raw_handle() as usize;
            let (enter_tx, enter_rx) = mpsc::sync_channel(1);
            let (before_tx, before_rx) = mpsc::sync_channel(1);
            let (returned_tx, returned_rx) = mpsc::sync_channel(1);
            let (after_tx, after_rx) = mpsc::sync_channel(1);
            let (cancel_tx, cancel_rx) = mpsc::sync_channel(1);
            let (result_tx, result_rx) = mpsc::sync_channel(1);
            let mut pipe = Pipe::start(
                reader,
                None,
                Instant::now() + Duration::from_secs(2),
                Some(Hooks {
                    entering: enter_tx,
                    before: if before_entry { Some(before_rx) } else { None },
                    returned: returned_tx,
                    after: after_rx,
                    cancelled: cancel_tx,
                    startup: None,
                }),
            )
            .unwrap();
            let retired = Arc::clone(&pipe.retired);
            let thread_handle = pipe.thread_handle;
            let caller = thread::spawn(move || {
                let result = pipe.read(&mut [0u8; 1], Instant::now() + Duration::from_millis(200));
                assert!(result_tx.send((result.map_err(|e| e.kind()), pipe)).is_ok());
            });
            assert_eq!(enter_rx.recv_timeout(Duration::from_secs(2)).unwrap(), 1);
            let (accepted, error) = cancel_rx.recv_timeout(Duration::from_secs(2)).unwrap();
            assert!(retired.load(Ordering::Acquire));
            assert!(live(thread_handle));
            assert!(live(raw));
            assert!(matches!(
                result_rx.try_recv(),
                Err(mpsc::TryRecvError::Empty)
            ));
            if before_entry {
                assert_eq!(accepted, 0);
                assert_eq!(error, ERROR_NOT_FOUND);
                writer.write_all(b"x").unwrap();
                before_tx.send(()).unwrap();
            } else {
                // Positive native acceptance is itself the causal observation;
                // an entry race fails this cell rather than pretending it ran.
                assert_ne!(accepted, 0);
                assert_eq!(error, 0);
            }
            returned_rx.recv_timeout(Duration::from_secs(2)).unwrap();
            assert!(live(raw));
            assert!(live(thread_handle));
            assert!(matches!(
                result_rx.try_recv(),
                Err(mpsc::TryRecvError::Empty)
            ));
            after_tx.send(()).unwrap();
            let (result, mut retired_pipe) =
                result_rx.recv_timeout(Duration::from_secs(2)).unwrap();
            assert_eq!(result.unwrap_err(), io::ErrorKind::TimedOut);
            caller.join().unwrap();
            assert!(!live(raw));
            assert!(!live(thread_handle));
            assert!(retired_pipe.join.is_none());
            let generation = retired_pipe.generation;
            assert_eq!(
                retired_pipe
                    .read(&mut [0u8; 1], Instant::now() + Duration::from_secs(1))
                    .unwrap_err()
                    .kind(),
                io::ErrorKind::BrokenPipe
            );
            assert_eq!(retired_pipe.generation, generation);
        }
        #[test]
        fn cancellation_accepted_retains_worker_buffer_and_handles_until_completion() {
            cancellation_history(false);
        }
        #[test]
        fn cancellation_before_syscall_entry_retains_original_generation() {
            cancellation_history(true);
        }
        #[test]
        fn startup_deadline_retains_original_files_and_late_thread_handle_until_join() {
            let (reader, writer) = pair();
            let raw = reader.as_raw_handle() as usize;
            let (started_tx, started_rx) = mpsc::sync_channel(1);
            let (release_tx, release_rx) = mpsc::sync_channel(1);
            let (cancel_tx, cancel_rx) = mpsc::sync_channel(1);
            let (result_tx, result_rx) = mpsc::sync_channel(1);
            let (enter_tx, _enter_rx) = mpsc::sync_channel(1);
            let (returned_tx, _returned_rx) = mpsc::sync_channel(1);
            let (_after_tx, after_rx) = mpsc::sync_channel(1);
            let caller = thread::spawn(move || {
                let result = Pipe::start(
                    reader,
                    None,
                    Instant::now() + Duration::from_millis(100),
                    Some(Hooks {
                        entering: enter_tx,
                        before: None,
                        returned: returned_tx,
                        after: after_rx,
                        cancelled: cancel_tx,
                        startup: Some((started_tx, release_rx)),
                    }),
                );
                assert!(result_tx
                    .send(result.map(|_| ()).map_err(|e| e.kind()))
                    .is_ok());
            });
            started_rx.recv_timeout(Duration::from_secs(2)).unwrap();
            assert_eq!(
                cancel_rx.recv_timeout(Duration::from_secs(2)).unwrap(),
                (0, 0)
            );
            assert!(live(raw));
            assert!(matches!(
                result_rx.try_recv(),
                Err(mpsc::TryRecvError::Empty)
            ));
            release_tx.send(()).unwrap();
            assert_eq!(
                result_rx.recv_timeout(Duration::from_secs(2)).unwrap(),
                Err(io::ErrorKind::TimedOut)
            );
            caller.join().unwrap();
            assert!(!live(raw));
            drop(writer);
        }
        #[test]
        fn expired_startup_refuses_before_worker_allocation() {
            let (reader, writer) = pair();
            let raw = reader.as_raw_handle() as usize;
            assert!(
                matches!(Pipe::new(reader,None,Instant::now()),Err(e) if e.kind()==io::ErrorKind::TimedOut)
            );
            assert!(!live(raw));
            drop(writer);
        }
        #[test]
        fn completed_read_observed_after_original_end_retires_exact_worker() {
            let (reader, mut writer) = pair();
            let raw = reader.as_raw_handle() as usize;
            let mut pipe =
                Pipe::new(reader, None, Instant::now() + Duration::from_secs(2)).unwrap();
            let thread_handle = pipe.thread_handle;
            pipe.generation = 1;
            pipe.commands.send(Command::Read(1, vec![0; 1])).unwrap();
            writer.write_all(b"x").unwrap();
            let completion = pipe
                .completions
                .recv_timeout(Duration::from_secs(2))
                .unwrap();
            assert_eq!(completion.result.as_ref().unwrap(), &1);
            assert_eq!(completion.buffer, b"x");
            assert!(live(raw));
            assert!(live(thread_handle));
            assert!(matches!(pipe.accept_completion(completion,Instant::now()),
                Err(error) if error.kind()==io::ErrorKind::TimedOut));
            assert!(pipe.retired.load(Ordering::Acquire));
            assert!(pipe.join.is_none());
            assert!(!live(raw));
            assert!(!live(thread_handle));
            assert_eq!(
                pipe.read(&mut [0u8; 1], Instant::now() + Duration::from_secs(1))
                    .unwrap_err()
                    .kind(),
                io::ErrorKind::BrokenPipe
            );
            assert_eq!(pipe.generation, 1);
        }
        #[test]
        fn replacement_uses_same_worker_and_clears_inheritance_before_dispatch() {
            let (first, old_writer) = pair();
            let old_raw = first.as_raw_handle() as usize;
            let (new_reader, new_writer) = pair();
            // Independent channels are enough for replacement ownership; only
            // the new reader is touched, and it is never waited for here.
            let new_raw = new_reader.as_raw_handle() as usize;
            assert_ne!(
                unsafe {
                    SetHandleInformation(new_raw as _, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT)
                },
                0
            );
            let mut pipe = Pipe::new(first, None, Instant::now() + Duration::from_secs(1)).unwrap();
            let original_worker = pipe.thread_handle;
            pipe.replace(new_reader, None, Instant::now() + Duration::from_secs(1))
                .unwrap();
            assert_eq!(pipe.thread_handle, original_worker);
            assert!(!live(old_raw));
            let mut flags = 0;
            assert_ne!(unsafe { GetHandleInformation(new_raw as _, &mut flags) }, 0);
            assert_eq!(flags & HANDLE_FLAG_INHERIT, 0);
            pipe.retire(Instant::now()).unwrap();
            assert!(!live(new_raw));
            drop(old_writer);
            drop(new_writer);
        }
    }
}
#[cfg(windows)]
pub(crate) use win::Pipe;

#[cfg(any(test, feature = "tls"))]
pub(crate) struct DeadlineTcp {
    pub stream: std::net::TcpStream,
    pub end: Instant,
    pub read_budget: Option<usize>,
}
#[cfg(any(test, feature = "tls"))]
impl Read for DeadlineTcp {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        loop {
            self.stream.set_read_timeout(Some(remaining(self.end)?))?;
            let cap = self.read_budget.unwrap_or(buf.len()).min(buf.len());
            if cap == 0 {
                return Err(io::ErrorKind::InvalidData.into());
            }
            match self.stream.read(&mut buf[..cap]) {
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Ok(n) => {
                    if let Some(left) = self.read_budget.as_mut() {
                        *left -= n;
                    }
                    return Ok(n);
                }
                Err(e) => return Err(e),
            }
        }
    }
}
#[cfg(any(test, feature = "tls"))]
impl Write for DeadlineTcp {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        loop {
            self.stream.set_write_timeout(Some(remaining(self.end)?))?;
            match self.stream.write(buf) {
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                result => return result,
            }
        }
    }
    fn flush(&mut self) -> io::Result<()> {
        remaining(self.end)?;
        self.stream.flush()
    }
}

#[cfg(all(test, target_os = "linux"))]
mod posix_tests {
    use super::*;
    use std::{
        fs::File,
        os::fd::{AsRawFd, FromRawFd},
    };
    fn pair() -> (File, File) {
        let mut p = [-1; 2];
        assert_eq!(unsafe { libc::pipe2(p.as_mut_ptr(), libc::O_CLOEXEC) }, 0);
        unsafe { (File::from_raw_fd(p[0]), File::from_raw_fd(p[1])) }
    }
    #[test]
    fn partial_native_pipe_does_not_refresh_the_absolute_end() {
        let (read, mut write) = pair();
        let raw = read.as_raw_fd();
        let mut pipe = Pipe::new(read, None, Instant::now() + Duration::from_secs(1)).unwrap();
        write.write_all(b"x").unwrap();
        let mut one = [0u8; 1];
        pipe.read(&mut one, Instant::now() + Duration::from_secs(1))
            .unwrap();
        assert_eq!(one, [b'x']);
        assert_eq!(
            pipe.read(&mut one, Instant::now()).unwrap_err().kind(),
            io::ErrorKind::TimedOut
        );
        assert!(unsafe { libc::fcntl(raw, libc::F_GETFD) } >= 0);
        pipe.retire(Instant::now()).unwrap();
        assert_eq!(unsafe { libc::fcntl(raw, libc::F_GETFD) }, -1);
    }
    #[test]
    fn saturated_native_pipe_retains_files_until_retirement() {
        let (read, write) = pair();
        let raw = write.as_raw_fd();
        let mut pipe =
            Pipe::new(read, Some(write), Instant::now() + Duration::from_secs(1)).unwrap();
        let bytes = vec![0u8; snakepit_wire::CAP];
        assert_eq!(
            write_all(
                &mut pipe,
                &bytes,
                Instant::now() + Duration::from_millis(30)
            )
            .unwrap_err()
            .kind(),
            io::ErrorKind::TimedOut
        );
        assert!(unsafe { libc::fcntl(raw, libc::F_GETFD) } >= 0);
        pipe.retire(Instant::now()).unwrap();
        assert_eq!(unsafe { libc::fcntl(raw, libc::F_GETFD) }, -1);
    }
}
#[cfg(test)]
mod tcp_tests {
    use super::*;
    use std::net::{TcpListener, TcpStream};
    #[test]
    fn actual_tcp_partial_prefix_has_one_original_end() {
        let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0)).unwrap();
        let mut peer = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let (stream, _) = listener.accept().unwrap();
        let end = Instant::now() + Duration::from_secs(1);
        let mut io = DeadlineTcp {
            stream,
            end,
            read_budget: None,
        };
        peer.write_all(b"x").unwrap();
        let mut byte = [0u8; 1];
        assert_eq!(Read::read(&mut io, &mut byte).unwrap(), 1);
        io.end = Instant::now();
        assert_eq!(
            Read::read(&mut io, &mut byte).unwrap_err().kind(),
            io::ErrorKind::TimedOut
        );
        assert_eq!(
            Write::write(&mut io, b"x").unwrap_err().kind(),
            io::ErrorKind::TimedOut
        );
    }
}
