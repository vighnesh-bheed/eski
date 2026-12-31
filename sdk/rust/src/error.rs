use std::fmt;

use redis::{ErrorKind, RedisError, ServerError};

use crate::contract::ERRORS;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub enum Code {
    ScopeMissing,
    ScopeConflict,
    ScopeInvalid,
    ScopeRejected,
    CommandRefused,
    PermissionDenied,
    AuthenticationFailed,
    IdentityMismatch,
    AccessControlUnavailable,
    OperatorRequired,
    NameInUse,
    QuotaExceeded,
    OutOfMemory,
    TransactionAborted,
    ConnectionLost,
    Timeout,
    Unsupported,
    ServerError,
}

const CODES: &[(Code, &str)] = &[
    (Code::ScopeMissing, "scope_missing"),
    (Code::ScopeConflict, "scope_conflict"),
    (Code::ScopeInvalid, "scope_invalid"),
    (Code::ScopeRejected, "scope_rejected"),
    (Code::CommandRefused, "command_refused"),
    (Code::PermissionDenied, "permission_denied"),
    (Code::AuthenticationFailed, "authentication_failed"),
    (Code::IdentityMismatch, "identity_mismatch"),
    (Code::AccessControlUnavailable, "access_control_unavailable"),
    (Code::OperatorRequired, "operator_required"),
    (Code::NameInUse, "name_in_use"),
    (Code::QuotaExceeded, "quota_exceeded"),
    (Code::OutOfMemory, "out_of_memory"),
    (Code::TransactionAborted, "transaction_aborted"),
    (Code::ConnectionLost, "connection_lost"),
    (Code::Timeout, "timeout"),
    (Code::Unsupported, "unsupported"),
    (Code::ServerError, "server_error"),
];

impl Code {
    pub fn as_str(self) -> &'static str {
        CODES
            .iter()
            .find(|(code, _)| *code == self)
            .map_or("server_error", |(_, name)| name)
    }

    fn named(name: &str) -> Option<Self> {
        CODES.iter().find(|(_, known)| *known == name).map(|(code, _)| *code)
    }

    fn of_reply(message: &str) -> Self {
        ERRORS
            .iter()
            .find(|(prefix, _)| message.starts_with(prefix))
            .and_then(|(_, name)| Self::named(name))
            .unwrap_or(Self::ServerError)
    }

    pub fn of_server_error(error: &ServerError) -> Self {
        Self::of_reply(&reply(error.code(), error.details()))
    }
}

impl fmt::Display for Code {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        out.write_str(self.as_str())
    }
}

#[derive(Clone, Debug)]
pub struct Error {
    code: Code,
    message: String,
    outcome_unknown: bool,
    source: Option<RedisError>,
}

pub type Result<T, E = Error> = std::result::Result<T, E>;

fn reply(code: &str, detail: Option<&str>) -> String {
    detail.map_or_else(|| code.to_owned(), |detail| format!("{code} {detail}"))
}

fn ungrouped(text: &str) -> bool {
    text == "ERR EXEC without MULTI" || text.starts_with("NOPERM ") && text.ends_with(" 'multi' command")
}

impl Error {
    pub(crate) fn new(code: Code, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            outcome_unknown: false,
            source: None,
        }
    }

    pub fn code(&self) -> Code {
        self.code
    }

    pub fn outcome_unknown(&self) -> bool {
        self.outcome_unknown
    }

    pub(crate) fn from_redis(error: RedisError, writes: bool) -> Self {
        let mut unknown = false;
        let (code, message) = if let Some(name) = error.code().and_then(Code::named) {
            (name, error.detail().unwrap_or_default().to_owned())
        } else if error.is_timeout() {
            unknown = writes;
            (Code::Timeout, error.to_string())
        } else if error.is_connection_refusal() {
            (Code::ConnectionLost, error.to_string())
        } else if error.is_io_error() || error.is_connection_dropped() {
            unknown = writes;
            (Code::ConnectionLost, error.to_string())
        } else if error.kind() == ErrorKind::AuthenticationFailed {
            (Code::AuthenticationFailed, error.to_string())
        } else {
            let text = reply(error.code().unwrap_or_default(), error.detail());
            unknown = ungrouped(&text) || writes && matches!(error.kind(), ErrorKind::Parse | ErrorKind::UnexpectedReturnType);
            (Code::of_reply(&text), text)
        };
        let message = if message.trim().is_empty() {
            error.to_string()
        } else {
            message
        };
        Self {
            code,
            message,
            outcome_unknown: unknown,
            source: Some(error),
        }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(out, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for Error {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        self.source.as_ref().map(|error| error as _)
    }
}

impl From<RedisError> for Error {
    fn from(error: RedisError) -> Self {
        Self::from_redis(error, true)
    }
}

impl From<redis::ParsingError> for Error {
    fn from(error: redis::ParsingError) -> Self {
        Self::from_redis(error.into(), false)
    }
}

impl From<serde_json::Error> for Error {
    fn from(error: serde_json::Error) -> Self {
        Self::new(Code::ServerError, error.to_string())
    }
}

impl From<Error> for RedisError {
    fn from(error: Error) -> Self {
        match error.source {
            Some(source) => source,
            None => redis::make_extension_error(error.code.as_str().to_owned(), Some(error.message)),
        }
    }
}
