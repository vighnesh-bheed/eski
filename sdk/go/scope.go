package eski

import (
	"context"
	"regexp"
	"strings"
)

type Scope struct {
	Owner   string
	Shared  bool
	Label   string
	Trust   string
	Context string
	Token   string
}

type scopeKey struct{}

const namePattern = `[A-Za-z0-9][A-Za-z0-9_-]*(?: [A-Za-z0-9][A-Za-z0-9_-]*)*`

var (
	ownerForm   = regexp.MustCompile(`\A[\x21-\x7e]{1,128}\z`)
	labelForm   = regexp.MustCompile(`\A` + namePattern + `(?://` + namePattern + `(?:/` + namePattern + `)*)?\z`)
	trustForm   = regexp.MustCompile(`\A` + namePattern + `\z`)
	contextForm = regexp.MustCompile(`\A[0-9a-f]{32}\z`)
	tokenForm   = regexp.MustCompile(`\A(?:[0-9a-f]{2})+\.[0-9a-f]{128}\z`)
)

func invalid(message string) error {
	return &Error{Code: ScopeInvalid, Message: message}
}

func (s Scope) Validate() error {
	for _, part := range []struct {
		name, value string
		form        *regexp.Regexp
	}{
		{"owner", s.Owner, ownerForm}, {"label", s.Label, labelForm}, {"trust", s.Trust, trustForm},
		{"context", s.Context, contextForm}, {"token", s.Token, tokenForm},
	} {
		if part.value != "" && !part.form.MatchString(part.value) {
			return invalid("the " + part.name + " of the scope is malformed")
		}
	}
	if s.Owner == "*" {
		return invalid("the owner of the scope is malformed")
	}
	if reservedNames[strings.ToUpper(s.Label)] || reservedNames[strings.ToUpper(s.Trust)] {
		return invalid("the label or trust level of the scope is a reserved word")
	}
	subjects := 0
	for _, present := range []bool{s.Owner != "", s.Shared, s.Context != "", s.Token != ""} {
		if present {
			subjects++
		}
	}
	switch {
	case subjects > 1:
		return invalid("a scope names one of owner, shared, context or token")
	case subjects == 0 && s.Label == "":
		return invalid("a scope needs an owner, shared, a label, a context or a token")
	case s.Trust != "" && s.Label == "":
		return invalid("a trust level needs a label")
	case s.Label != "" && (s.Context != "" || s.Token != ""):
		return invalid("a context or token already carries its label")
	}
	return nil
}

func (s Scope) String() string {
	words := make([]string, 0, 6)
	for _, word := range s.wire()[2:] {
		words = append(words, word.(string))
	}
	if s.Context != "" || s.Token != "" {
		words[1] = "(hidden)"
	}
	return strings.Join(words, " ")
}

func (s Scope) GoString() string {
	return "eski.Scope(" + s.String() + ")"
}

func (s Scope) subject() [2]string {
	switch {
	case s.Owner != "":
		return [2]string{"owner", s.Owner}
	case s.Shared:
		return [2]string{"shared"}
	case s.Context != "":
		return [2]string{"context", s.Context}
	case s.Token != "":
		return [2]string{"token", s.Token}
	}
	return [2]string{"login"}
}

func (s Scope) wire() []any {
	words := []any{"LABEL", "AS"}
	if s.Context != "" {
		return append(words, "CONTEXT", s.Context)
	}
	if s.Token != "" {
		return append(words, "TOKEN", s.Token)
	}
	if s.Label != "" {
		words = append(words, s.Label)
	}
	if s.Trust != "" {
		words = append(words, "TRUST", s.Trust)
	}
	if s.Owner != "" {
		words = append(words, "OWNER", s.Owner)
	} else if s.Shared {
		words = append(words, "SHARED")
	}
	return words
}

func WithScope(ctx context.Context, scope Scope) (context.Context, error) {
	if err := scope.Validate(); err != nil {
		return ctx, err
	}
	if outer, ok := ScopeFrom(ctx); ok && outer.subject() != scope.subject() {
		return ctx, &Error{Code: ScopeConflict, Message: "a nested scope must keep the subject of the scope around it"}
	}
	return context.WithValue(ctx, scopeKey{}, scope), nil
}

func ScopeFrom(ctx context.Context) (Scope, bool) {
	scope, ok := ctx.Value(scopeKey{}).(Scope)
	return scope, ok
}
