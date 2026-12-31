package eski

import (
	"context"
	"errors"
	"io"
	"net"
	"regexp"
	"strings"
	"syscall"

	"github.com/redis/go-redis/v9"
)

type Code string

var ungrouped = regexp.MustCompile(`^(?:ERR EXEC without MULTI|NOPERM .*'multi' command)$`)

const (
	ScopeMissing             Code = "scope_missing"
	ScopeConflict            Code = "scope_conflict"
	ScopeInvalid             Code = "scope_invalid"
	ScopeRejected            Code = "scope_rejected"
	CommandRefused           Code = "command_refused"
	PermissionDenied         Code = "permission_denied"
	AuthenticationFailed     Code = "authentication_failed"
	IdentityMismatch         Code = "identity_mismatch"
	AccessControlUnavailable Code = "access_control_unavailable"
	OperatorRequired         Code = "operator_required"
	NameInUse                Code = "name_in_use"
	QuotaExceeded            Code = "quota_exceeded"
	OutOfMemory              Code = "out_of_memory"
	TransactionAborted       Code = "transaction_aborted"
	ConnectionLost           Code = "connection_lost"
	Timeout                  Code = "timeout"
	Unsupported              Code = "unsupported"
	ServerError              Code = "server_error"
)

type Error struct {
	Code           Code
	Message        string
	OutcomeUnknown bool
	Err            error
}

func (e *Error) Error() string {
	return "eski: " + string(e.Code) + ": " + e.Message
}

func (e *Error) Unwrap() error {
	return e.Err
}

func CodeOf(err error) Code {
	var found *Error
	if errors.As(err, &found) {
		return found.Code
	}
	var reply redis.Error
	if errors.As(err, &reply) && !errors.Is(err, redis.Nil) {
		return replyCode(reply.Error())
	}
	return ""
}

func replyCode(message string) Code {
	for _, entry := range errorPrefixes {
		if strings.HasPrefix(message, entry.prefix) {
			return Code(entry.code)
		}
	}
	return ServerError
}

func lost(err error) bool {
	var operation *net.OpError
	return errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, net.ErrClosed) ||
		errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.EPIPE) || errors.As(err, &operation)
}

func dialing(err error) bool {
	var operation *net.OpError
	return errors.As(err, &operation) && operation.Op == "dial"
}

func translate(err error, writes bool) error {
	var known *Error
	var reply redis.Error
	var network net.Error
	switch {
	case err == nil, errors.Is(err, redis.Nil), errors.As(err, &known), errors.Is(err, context.Canceled):
		return err
	case errors.Is(err, redis.TxFailedErr):
		return &Error{Code: TransactionAborted, Message: err.Error(), Err: err}
	case errors.Is(err, redis.ErrPoolTimeout):
		return &Error{Code: Timeout, Message: err.Error(), Err: err}
	case errors.Is(err, redis.ErrClosed), dialing(err):
		return &Error{Code: ConnectionLost, Message: err.Error(), Err: err}
	case errors.Is(err, context.DeadlineExceeded), errors.As(err, &network) && network.Timeout():
		return &Error{Code: Timeout, Message: err.Error(), OutcomeUnknown: writes, Err: err}
	case lost(err):
		return &Error{Code: ConnectionLost, Message: err.Error(), OutcomeUnknown: writes, Err: err}
	case errors.As(err, &reply):
		if code := replyCode(reply.Error()); code != ServerError {
			return &Error{Code: code, Message: reply.Error(), OutcomeUnknown: ungrouped.MatchString(reply.Error()), Err: err}
		}
	}
	return err
}
