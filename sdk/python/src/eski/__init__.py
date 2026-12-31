from .admin import EskiAdmin
from .client import Eski
from .errors import (
    AccessControlUnavailable,
    AuthenticationFailed,
    CommandRefused,
    ConnectionLost,
    EskiError,
    IdentityMismatch,
    NameInUse,
    OperationTimeout,
    OperatorRequired,
    OutOfMemory,
    PermissionDenied,
    QuotaExceeded,
    ScopeConflict,
    ScopeError,
    ScopeInvalid,
    ScopeMissing,
    ScopeRejected,
    TransactionAborted,
    Unsupported,
    error_code,
)
from .models import ContextInfo, Field, Forgotten, Hit, OwnerInfo, Provenance, SearchResult, VectorMatch, WhoAmI
from .scope import Scope, current_scope, scope
from .token import encode_token, token_statement

__version__ = "0.1.0"

__all__ = [
    "AccessControlUnavailable", "AuthenticationFailed", "CommandRefused", "ConnectionLost", "ContextInfo", "Eski", "EskiAdmin",
    "EskiError", "Field", "Forgotten", "Hit", "IdentityMismatch", "NameInUse", "OperationTimeout", "OperatorRequired",
    "OutOfMemory", "OwnerInfo", "PermissionDenied", "Provenance", "QuotaExceeded", "Scope", "ScopeConflict", "ScopeError",
    "ScopeInvalid", "ScopeMissing", "ScopeRejected", "SearchResult", "TransactionAborted", "Unsupported",
    "VectorMatch", "WhoAmI", "current_scope", "encode_token", "error_code", "scope", "token_statement",
]
