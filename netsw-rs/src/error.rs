//! Errors mirror the Python exception classes, because the CLI prints only the class name
//! ("netsw: ValueError. Check rules, ...") and never raw details that could contain credentials.
use std::fmt;
use std::io;

#[derive(Debug)]
pub enum Error {
    /// A Python exception, by class name (ValueError, KeyError, RuntimeError, OSError, ...).
    Py(&'static str, String),
    /// `raise SystemExit("message")`: printed as-is, exit status 1.
    Exit(String),
    /// BlockingIOError from a held flock.
    Busy,
    /// Raised when the TUN check fails, so `up` can restore local mode.
    TunCheckFailed,
    /// A timeout with the connection stage (health.TraceTimeout).
    TraceTimeout(&'static str),
}

pub type Result<T> = std::result::Result<T, Error>;

impl Error {
    pub fn value(msg: impl Into<String>) -> Self { Error::Py("ValueError", msg.into()) }
    pub fn key(msg: impl Into<String>) -> Self { Error::Py("KeyError", msg.into()) }
    pub fn runtime(msg: impl Into<String>) -> Self { Error::Py("RuntimeError", msg.into()) }
    pub fn os(msg: impl Into<String>) -> Self { Error::Py("OSError", msg.into()) }
    pub fn exit(msg: impl Into<String>) -> Self { Error::Exit(msg.into()) }

    /// Python class name, as printed by the CLI and in switch.log.
    pub fn class(&self) -> &'static str {
        match self {
            Error::Py(c, _) => c,
            Error::Exit(_) => "SystemExit",
            Error::Busy => "BlockingIOError",
            Error::TunCheckFailed => "TunCheckFailed",
            Error::TraceTimeout(_) => "TraceTimeout",
        }
    }

    /// `except (TimeoutError, ConnectionError)` in verified_exit.
    pub fn is_timeout_or_connection(&self) -> bool {
        matches!(self, Error::TraceTimeout(_))
            || matches!(self.class(), "TimeoutError" | "ConnectionRefusedError" | "ConnectionResetError"
                | "ConnectionAbortedError" | "BrokenPipeError" | "RemoteDisconnected" | "ConnectionError")
    }

    pub fn is_timeout(&self) -> bool { matches!(self, Error::TraceTimeout(_)) || self.class() == "TimeoutError" }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Py(c, m) => write!(f, "{c}: {m}"),
            Error::Exit(m) => write!(f, "{m}"),
            Error::Busy => write!(f, "BlockingIOError"),
            Error::TunCheckFailed => write!(f, "TunCheckFailed"),
            Error::TraceTimeout(stage) => write!(f, "TraceTimeout: {stage}"),
        }
    }
}

/// Map I/O errors to the Python OSError subclass names.
impl From<io::Error> for Error {
    fn from(e: io::Error) -> Self {
        use io::ErrorKind::*;
        if e.raw_os_error() == Some(libc::EWOULDBLOCK) {
            return Error::Busy;
        }
        let class = match e.kind() {
            NotFound => "FileNotFoundError",
            PermissionDenied => "PermissionError",
            AlreadyExists => "FileExistsError",
            ConnectionRefused => "ConnectionRefusedError",
            ConnectionReset => "ConnectionResetError",
            ConnectionAborted => "ConnectionAbortedError",
            BrokenPipe => "BrokenPipeError",
            TimedOut | WouldBlock => "TimeoutError",
            UnexpectedEof => "RemoteDisconnected",
            InvalidData | InvalidInput => "ValueError",
            _ => "OSError",
        };
        Error::Py(class, e.to_string())
    }
}

impl From<serde_json::Error> for Error {
    fn from(e: serde_json::Error) -> Self { Error::Py("JSONDecodeError", e.to_string()) }
}

impl From<serde_yaml::Error> for Error {
    fn from(e: serde_yaml::Error) -> Self { Error::value(format!("YAML: {e}")) }
}
