package eski

import (
	"bytes"
	"context"
	"slices"
	"strconv"
	"strings"

	"github.com/redis/go-redis/v9"
)

type mode int

const (
	scoped mode = iota
	fixed
	ordinary
	admin
)

type identity struct {
	mode      mode
	owner     string
	greetings func([]string) bool
	database  int
}

type (
	verifyingKey struct{}
	contextsKey  struct{}
)

type hook struct {
	identity
}

type prefixed struct {
	redis.Cmder
	arguments []any
}

func (p *prefixed) Args() []any {
	return p.arguments
}

var containers = func() map[string]bool {
	found := map[string]bool{}
	for name := range refusedCommands {
		if first, _, ok := strings.Cut(name, "|"); ok {
			found[first] = true
		}
	}
	return found
}()

func greetings(username, password, name string) func([]string) bool {
	hello := []string{"hello", strconv.Itoa(protocol)}
	var logins [][]string
	switch {
	case username != "":
		hello = append(hello, "auth", username, password)
		logins = [][]string{{"auth", username, password}}
	case password != "":
		hello = append(hello, "auth", "default", password)
		logins = [][]string{{"auth", password}, {"auth", "default", password}}
	}
	if name != "" {
		hello = append(hello, "setname", name)
	}
	accepted := append(logins, hello)
	return func(words []string) bool {
		return slices.ContainsFunc(accepted, func(known []string) bool { return slices.Equal(known, words) })
	}
}

func refused(name, group string) error {
	return &Error{Code: CommandRefused, Message: strings.ToUpper(strings.Replace(name, "|", " ", 1)) + " is not sent through a scoped client (" + group + " command)"}
}

func readable(argument any) bool {
	switch argument.(type) {
	case string, []byte:
		return true
	}
	return false
}

func names(arguments []any) (first, joined string, head []any) {
	if len(arguments) == 0 {
		return "", "", nil
	}
	switch value := arguments[0].(type) {
	case string:
		for word := range strings.FieldsSeq(value) {
			head = append(head, word)
		}
	case []byte:
		for word := range bytes.FieldsSeq(value) {
			head = append(head, string(word))
		}
	}
	if len(head) == 0 {
		return "", "", nil
	}
	first = strings.ToLower(head[0].(string))
	second := ""
	if len(head) > 1 {
		second = head[1].(string)
	} else if len(arguments) > 1 {
		switch value := arguments[1].(type) {
		case string:
			second = value
		case []byte:
			second = string(value)
		}
	}
	return first, first + "|" + strings.ToLower(second), head
}

func (h *hook) handshake(cmd redis.Cmder) bool {
	arguments := cmd.Args()
	first, joined, _ := names(arguments)
	switch first {
	case "hello", "auth", "select":
	default:
		return joined == "client|setinfo" || joined == "client|setname"
	}
	words := make([]string, len(arguments))
	for at, argument := range arguments {
		switch value := argument.(type) {
		case string:
			words[at] = value
		case int:
			words[at] = strconv.Itoa(value)
		default:
			return false
		}
	}
	if first == "select" {
		return h.database != 0 && slices.Equal(words, []string{"select", strconv.Itoa(h.database)})
	}
	return h.greetings(words)
}

func (h *hook) effective(ctx context.Context) (Scope, bool, error) {
	scope, ok := ScopeFrom(ctx)
	switch {
	case h.mode == admin:
		return Scope{}, false, nil
	case h.mode == ordinary && ok:
		return Scope{}, false, &Error{Code: ScopeConflict, Message: "an ordinary client does not take a scope"}
	case h.mode == fixed && ok && scope.Owner != h.owner:
		return Scope{}, false, &Error{Code: ScopeConflict, Message: "the scope belongs to another subject than the fixed owner"}
	case h.mode == scoped && !ok:
		return Scope{}, false, &Error{Code: ScopeMissing, Message: "no scope is bound"}
	}
	return scope, ok, nil
}

func watching(cmd redis.Cmder, first string) bool {
	status, ok := cmd.(*redis.StatusCmd)
	return ok && status != nil && (first == "watch" || first == "unwatch")
}

func (h *hook) wrap(ctx context.Context, cmd redis.Cmder, single bool) (redis.Cmder, bool, error) {
	arguments := cmd.Args()
	first, joined, head := names(arguments)
	retryable := retryableCommands[first] || retryableCommands[joined]
	if h.mode == ordinary || h.mode == admin {
		_, _, err := h.effective(ctx)
		return cmd, retryable, err
	}
	if h.handshake(cmd) || ctx.Value(verifyingKey{}) != nil && joined == "label|whoami" {
		return cmd, false, nil
	}
	if first == "" {
		return nil, false, &Error{Code: CommandRefused, Message: "a command needs a name"}
	}
	if len(head) == 1 && containers[first] && len(arguments) > 1 && !readable(arguments[1]) {
		return nil, false, &Error{Code: CommandRefused, Message: "the subcommand of " + strings.ToUpper(first) + " is a string or bytes"}
	}
	for _, name := range []string{first, joined} {
		group, found := refusedCommands[name]
		if !found || single && watching(cmd, first) || group == "context" && ctx.Value(contextsKey{}) != nil {
			continue
		}
		return nil, false, refused(name, group)
	}
	if unscopedCommands[first] {
		return cmd, retryable, nil
	}
	scope, ok, err := h.effective(ctx)
	if err != nil {
		return nil, false, err
	}
	if !ok {
		return cmd, retryable, nil
	}
	return &prefixed{Cmder: cmd, arguments: append(append(scope.wire(), head...), arguments[1:]...)}, retryable, nil
}

func (h *hook) DialHook(next redis.DialHook) redis.DialHook {
	return next
}

func (h *hook) ProcessHook(next redis.ProcessHook) redis.ProcessHook {
	return func(ctx context.Context, cmd redis.Cmder) error {
		wrapped, retryable, err := h.wrap(ctx, cmd, true)
		if err != nil {
			cmd.SetErr(err)
			return err
		}
		err = next(ctx, wrapped)
		if retryable && err != nil && CodeOf(translate(err, false)) == ConnectionLost && !dialing(err) && ctx.Err() == nil {
			cmd.SetErr(nil)
			err = next(ctx, wrapped)
		}
		err = translate(err, !retryable)
		cmd.SetErr(err)
		return err
	}
}

func transaction(cmds []redis.Cmder) bool {
	if len(cmds) < 2 {
		return false
	}
	begin, first := cmds[0].(*redis.StatusCmd)
	end, last := cmds[len(cmds)-1].(*redis.SliceCmd)
	return first && last && begin.Name() == "multi" && end.Name() == "exec"
}

func (h *hook) ProcessPipelineHook(next redis.ProcessPipelineHook) redis.ProcessPipelineHook {
	return func(ctx context.Context, cmds []redis.Cmder) error {
		wrapped := make([]redis.Cmder, len(cmds))
		var prefix []any
		fail := func(err error) error {
			for _, cmd := range cmds {
				cmd.SetErr(err)
			}
			return err
		}
		inner := cmds
		if transaction(cmds) {
			inner = cmds[1 : len(cmds)-1]
			if scope, ok, err := h.effective(ctx); err != nil {
				return fail(err)
			} else if ok {
				prefix = scope.wire()
			}
			wrapped[0], wrapped[len(cmds)-1] = cmds[0], cmds[len(cmds)-1]
			if prefix != nil {
				wrapped[0] = redis.NewStatusCmd(ctx, append(append([]any{}, prefix...), "MULTI")...)
				wrapped[len(cmds)-1] = &prefixed{Cmder: cmds[len(cmds)-1], arguments: append(append([]any{}, prefix...), "EXEC")}
			}
		}
		offset := (len(cmds) - len(inner)) / 2
		for at, cmd := range inner {
			ready, _, err := h.wrap(ctx, cmd, false)
			if err != nil {
				return fail(err)
			}
			wrapped[at+offset] = ready
		}
		err := translate(next(ctx, wrapped), true)
		if wrapped[0] != cmds[0] && offset == 1 {
			cmds[0].SetErr(wrapped[0].Err())
		}
		for _, cmd := range cmds {
			cmd.SetErr(translate(cmd.Err(), true))
		}
		return err
	}
}
