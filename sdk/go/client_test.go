package eski_test

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/redis/go-redis/v9"
	eski "github.com/vighnesh-bheed/eski/sdk/go"
)

var (
	alice = eski.Scope{Label: "INTERNAL", Owner: "alice"}
	bob   = eski.Scope{Label: "INTERNAL", Owner: "bob"}
)

func open(t testing.TB, login string, change func(*eski.Options)) *eski.Client {
	t.Helper()
	settings := options(object{"login": login})
	if change != nil {
		change(&settings)
	}
	client, err := eski.NewClient(settings)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { client.Close() })
	return client
}

type marshalled string

func (m marshalled) MarshalBinary() ([]byte, error) {
	return []byte(m), nil
}

func pointer(value string) *string {
	return &value
}

func administrator(t testing.TB) *eski.Admin {
	t.Helper()
	settings := options(object{"login": "operator"})
	client, err := eski.NewAdmin(eski.Options{Addr: settings.Addr, Username: "operator", Password: settings.Password})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { client.Close() })
	return client
}

func within(t testing.TB, scope eski.Scope) context.Context {
	t.Helper()
	ctx, err := eski.WithScope(t.Context(), scope)
	if err != nil {
		t.Fatal(err)
	}
	return ctx
}

func wants(t testing.TB, err error, code eski.Code) {
	t.Helper()
	if eski.CodeOf(err) != code {
		t.Fatalf("expected %s, got %v", code, err)
	}
}

func TestTypedCommandsKeepTheScope(t *testing.T) {
	control(t, "reset")
	client := open(t, "pooled", nil)
	own, other := within(t, alice), within(t, bob)
	if err := client.JSONSet(own, "doc:1", "$", `{"kind":"note"}`).Err(); err != nil {
		t.Fatal(err)
	}
	if value := client.JSONGet(own, "doc:1").Val(); value != `{"kind":"note"}` {
		t.Fatal(value)
	}
	if value, err := client.JSONGet(other, "doc:1").Result(); value != "" || err != nil && err != redis.Nil {
		t.Fatal(value, err)
	}
	if err := client.HSet(own, "h", "a", 1, "b", "2").Err(); err != nil {
		t.Fatal(err)
	}
	if found := client.HGetAll(own, "h").Val(); len(found) != 2 || found["a"] != "1" {
		t.Fatal(found)
	}
	if found := client.HGetAll(other, "h").Val(); len(found) != 0 {
		t.Fatal(found)
	}
	wants(t, client.HGetAll(t.Context(), "h").Err(), eski.ScopeMissing)
	keys := client.Scan(own, 0, "*", 10).Iterator()
	seen := 0
	for keys.Next(own) {
		seen++
	}
	if keys.Err() != nil || seen != 2 {
		t.Fatal(seen, keys.Err())
	}
}

func TestRawCommandsCannotChangeTheIdentity(t *testing.T) {
	control(t, "reset")
	client := open(t, "pooled", nil)
	ctx := within(t, alice)
	for _, command := range [][]any{
		{[]byte("AUTH"), "bob", "x"}, {"LABEL\tAS OWNER bob GET", "k"}, {" label  as", "x"}, {[]byte("client reply"), "off"}, {7}, {},
		{"HELLO", "2"}, {"CLIENT", pointer("REPLY"), "OFF"}, {"LABEL", marshalled("AS"), "OWNER", "bob", "GET", "k"}, {"SCRIPT", 7}, {"HELLO", 2, "AUTH", "bob", settings.Logins["bob"]}, {"AUTH", "bob", settings.Logins["bob"]}, {"SELECT", 1},
	} {
		if len(command) > 0 {
			wants(t, client.Do(ctx, command...).Err(), eski.CommandRefused)
		}
		_, err := client.Pipelined(ctx, func(pipe redis.Pipeliner) error {
			pipe.Set(ctx, "k", "v", 0)
			pipe.Do(ctx, command...)
			return nil
		})
		if len(command) > 0 {
			wants(t, err, eski.CommandRefused)
		}
	}
	wants(t, client.Process(ctx, redis.NewStatusCmd(ctx, "multi")), eski.CommandRefused)
	wants(t, client.Process(ctx, redis.NewStatusCmd(ctx, "watch", "k")), eski.CommandRefused)
	_, err := client.Pipelined(ctx, func(pipe redis.Pipeliner) error { return pipe.Process(ctx, redis.NewStatusCmd(ctx, "watch", "k")) })
	wants(t, err, eski.CommandRefused)
	if who, err := client.WhoAmI(ctx); err != nil || who.Owner != "alice" {
		t.Fatal(who, err)
	}
}

func TestEveryHandshakeIsAccepted(t *testing.T) {
	control(t, "reset")
	named := open(t, "pooled", func(o *eski.Options) { o.ClientName = "worker" })
	ctx := within(t, alice)
	if name, err := named.ClientGetName(ctx).Result(); err != nil || name != "worker" {
		t.Fatal(name, err)
	}
	operator := administrator(t)
	secret := "a-default-secret"
	if err := operator.Do(ctx, "ACL", "SETUSER", "default", "on", "resetpass", ">"+secret, "~*", "&*", "+@all", "clearance:*", "owners:*").Err(); err != nil {
		t.Fatal(err)
	}
	defer operator.Do(context.Background(), "ACL", "SETUSER", "default", "reset")
	for _, name := range []string{"", "worker"} {
		client := open(t, "pooled", func(o *eski.Options) { o.Username, o.Password, o.ClientName = "", secret, name })
		if err := client.Set(ctx, "k", "v", 0).Err(); err != nil {
			t.Fatal(name, err)
		}
	}
}

func TestPrintedClientsHideThePassword(t *testing.T) {
	client := open(t, "pooled", nil)
	operator := administrator(t)
	for _, format := range []string{"%v", "%s", "%+v", "%#v"} {
		shown := fmt.Sprintf(format, client) + fmt.Sprintf(format, *operator) + fmt.Sprintf(format, operator) + fmt.Sprintf(format, struct{ Client *eski.Client }{client})
		if strings.Contains(shown, settings.Logins["pooled"]) || strings.Contains(shown, settings.Logins["operator"]) {
			t.Fatalf("%s shows a password", format)
		}
	}
}

func TestUngroupedTransactionsAreReported(t *testing.T) {
	control(t, "reset")
	operator := administrator(t)
	ctx := within(t, alice)
	if err := operator.Do(ctx, "ACL", "SETUSER", "moving", "reset", "on", ">moving", "~*", "&*", "+@all", "clearance:*", "owners:*", "-multi").Err(); err != nil {
		t.Fatal(err)
	}
	defer operator.Do(context.Background(), "ACL", "DELUSER", "moving")
	client := open(t, "pooled", func(o *eski.Options) { o.Username, o.Password = "moving", "moving" })
	_, err := client.TxPipelined(ctx, func(pipe redis.Pipeliner) error {
		pipe.Set(ctx, "a", "1", 0)
		pipe.Set(ctx, "b", "2", 0)
		return nil
	})
	var failure *eski.Error
	if !errors.As(err, &failure) || failure.Code != eski.PermissionDenied || !failure.OutcomeUnknown {
		t.Fatal(err)
	}
}

func TestScopesNestAndHide(t *testing.T) {
	ctx := within(t, alice)
	if _, err := eski.WithScope(ctx, bob); eski.CodeOf(err) != eski.ScopeConflict {
		t.Fatal(err)
	}
	if _, err := eski.WithScope(ctx, eski.Scope{Label: "PUBLIC", Owner: "alice"}); err != nil {
		t.Fatal(err)
	}
	hidden := eski.Scope{Token: token("alice", "token")}
	for _, format := range []string{"%v", "%s", "%+v", "%#v"} {
		if strings.Contains(fmt.Sprintf(format, hidden), hidden.Token) {
			t.Fatalf("%s shows the token", format)
		}
	}
}

func TestSubscriptionsFollowTheFixedOwner(t *testing.T) {
	control(t, "reset")
	fixed := func(name string) *eski.Client {
		return open(t, name, func(o *eski.Options) { o.FixedOwner = name })
	}
	own, other := fixed("alice"), fixed("bob")
	mine, err := own.Subscribe(t.Context(), "news")
	if err != nil {
		t.Fatal(err)
	}
	defer mine.Close()
	theirs, err := other.Subscribe(t.Context(), "news")
	if err != nil {
		t.Fatal(err)
	}
	defer theirs.Close()
	if heard, err := own.Publish(t.Context(), "news", "hello").Result(); err != nil || heard != 1 {
		t.Fatal(heard, err)
	}
	if message, err := mine.ReceiveMessage(t.Context()); err != nil || message.Payload != "hello" {
		t.Fatal(message, err)
	}
	if message, err := theirs.ReceiveTimeout(t.Context(), 200*time.Millisecond); err == nil {
		t.Fatal(message)
	}
	_, err = open(t, "pooled", nil).Subscribe(within(t, alice), "news")
	wants(t, err, eski.Unsupported)
	_, err = own.Subscribe(within(t, alice), "news")
	wants(t, err, eski.Unsupported)
	_, err = own.Subscribe(within(t, bob), "news")
	wants(t, err, eski.ScopeConflict)
	wrong := open(t, "bob", func(o *eski.Options) { o.FixedOwner = "alice" })
	_, err = wrong.Subscribe(t.Context(), "news")
	wants(t, err, eski.IdentityMismatch)
}

func TestLostWritesAreReported(t *testing.T) {
	control(t, "reset")
	client := open(t, "pooled", nil)
	ctx := within(t, alice)
	client.Set(ctx, "n", 0, 0)
	done := make(chan error)
	go func() { done <- client.BLPop(ctx, 5*time.Second, "never").Err() }()
	time.Sleep(200 * time.Millisecond)
	control(t, "drop pooled")
	err := <-done
	var failure *eski.Error
	if !errors.As(err, &failure) || failure.Code != eski.ConnectionLost || !failure.OutcomeUnknown {
		t.Fatal(err)
	}
	for turn := int64(1); turn <= 150; turn++ {
		control(t, "drop pooled")
		if value, err := client.Get(ctx, "n").Int64(); err != nil || value != turn-1 {
			t.Fatal(turn, value, err)
		}
		if value, err := client.Incr(ctx, "n").Result(); err != nil || value != turn {
			t.Fatal(turn, value, err)
		}
	}
}

func TestDeadlinesAndCancellation(t *testing.T) {
	control(t, "reset")
	client := open(t, "pooled", nil)
	ctx := within(t, alice)
	short, cancel := context.WithTimeout(ctx, 150*time.Millisecond)
	defer cancel()
	started := time.Now()
	err := client.BRPopLPush(short, "never", "other", 5*time.Second).Err()
	var failure *eski.Error
	if !errors.As(err, &failure) || failure.Code != eski.Timeout || !failure.OutcomeUnknown || time.Since(started) > 2*time.Second {
		t.Fatal(err, time.Since(started))
	}
	gone, stop := context.WithCancel(ctx)
	stop()
	if err := client.Set(gone, "k", "v", 0).Err(); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	if count := client.Exists(ctx, "k").Val(); count != 0 {
		t.Fatal("a cancelled write ran")
	}
	unreachable, err := eski.NewClient(eski.Options{Addr: "127.0.0.1:1"})
	if err != nil {
		t.Fatal(err)
	}
	defer unreachable.Close()
	err = unreachable.Set(ctx, "k", "v", 0).Err()
	if !errors.As(err, &failure) || failure.Code != eski.ConnectionLost || failure.OutcomeUnknown {
		t.Fatal(err)
	}
}

func TestErrorsUnwrapToTheLibrary(t *testing.T) {
	control(t, "reset")
	client := open(t, "pooled", nil)
	ctx := within(t, alice)
	err := client.Watch(ctx, func(tx *redis.Tx) error {
		client.Set(ctx, "w", "2", 0)
		_, err := tx.TxPipelined(ctx, func(pipe redis.Pipeliner) error {
			pipe.Set(ctx, "w", "3", 0)
			return nil
		})
		return err
	}, "w")
	wants(t, err, eski.TransactionAborted)
	if !errors.Is(err, redis.TxFailedErr) {
		t.Fatal(err)
	}
	if err := client.Get(ctx, "missing").Err(); err != redis.Nil {
		t.Fatal(err)
	}
	script := redis.NewScript(`return redis.call("GET", KEYS[1])`)
	if value, err := script.Run(ctx, client, []string{"w"}).Text(); err != nil || value != "2" {
		t.Fatal(value, err)
	}
	if _, err := eski.NewAdmin(eski.Options{}); eski.CodeOf(err) != eski.Unsupported {
		t.Fatal(err)
	}
	if _, err := eski.NewClient(eski.Options{Ordinary: true, FixedOwner: "alice"}); eski.CodeOf(err) != eski.ScopeConflict {
		t.Fatal(err)
	}
}

func TestTokensMatchTheServerFormat(t *testing.T) {
	statement, err := eski.TokenStatement(alice, settings.Tokens["audience"].(string), time.UnixMilli(4102444800000))
	if err != nil || string(statement) != token("alice", "statement") {
		t.Fatal(string(statement), err)
	}
	signature, _ := hex.DecodeString(token("alice", "signature"))
	encoded, err := eski.EncodeToken(statement, signature)
	if err != nil || encoded != token("alice", "token") {
		t.Fatal(encoded, err)
	}
	client := open(t, "signed", nil)
	if who, err := client.WhoAmI(within(t, eski.Scope{Token: encoded})); err != nil || who.Owner != "alice" {
		t.Fatal(who, err)
	}
}
