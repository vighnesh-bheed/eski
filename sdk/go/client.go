package eski

import (
	"context"
	"crypto/tls"
	"time"

	"github.com/redis/go-redis/v9"
	"github.com/redis/go-redis/v9/maintnotifications"
)

const protocol = 2

type Options struct {
	Addr       string
	Username   string
	Password   string
	FixedOwner string
	Ordinary   bool

	Network      string
	DB           int
	ClientName   string
	TLSConfig    *tls.Config
	DialTimeout  time.Duration
	ReadTimeout  time.Duration
	WriteTimeout time.Duration
	PoolSize     int
	MinIdleConns int
	PoolTimeout  time.Duration
}

type Client struct {
	redis.Cmdable
	inner    *redis.Client
	identity identity
}

func NewClient(options Options) (*Client, error) {
	who := identity{mode: scoped}
	switch {
	case options.Ordinary && options.FixedOwner != "":
		return nil, &Error{Code: ScopeConflict, Message: "an ordinary client has no fixed owner"}
	case options.Ordinary:
		who.mode = ordinary
	case options.FixedOwner != "":
		if err := (Scope{Owner: options.FixedOwner}).Validate(); err != nil {
			return nil, err
		}
		who.mode, who.owner = fixed, options.FixedOwner
	}
	return open(options, who), nil
}

func open(options Options, who identity) *Client {
	who.greetings, who.database = greetings(options.Username, options.Password, options.ClientName), options.DB
	settings := &redis.Options{
		Network: options.Network, Addr: options.Addr, Username: options.Username, Password: options.Password, DB: options.DB,
		ClientName: options.ClientName, TLSConfig: options.TLSConfig, DialTimeout: options.DialTimeout, ReadTimeout: options.ReadTimeout,
		WriteTimeout: options.WriteTimeout, PoolSize: options.PoolSize, MinIdleConns: options.MinIdleConns, PoolTimeout: options.PoolTimeout,
		Protocol: protocol, MaxRetries: -1, ContextTimeoutEnabled: true,
		MaintNotificationsConfig: &maintnotifications.Config{Mode: maintnotifications.ModeDisabled},
	}
	if who.mode != ordinary {
		settings.OnConnect = func(ctx context.Context, connection *redis.Conn) error {
			return who.verify(ctx, connection)
		}
	}
	inner := redis.NewClient(settings)
	inner.AddHook(&hook{identity: who})
	return &Client{Cmdable: inner, inner: inner, identity: who}
}

func (who identity) verify(ctx context.Context, connection *redis.Conn) error {
	reply, err := connection.Do(context.WithValue(ctx, verifyingKey{}, true), "LABEL", "WHOAMI").Result()
	if err != nil {
		return translate(err, false)
	}
	facts := pairs(reply)
	owners, known := facts["owners"]
	switch {
	case !known:
		return &Error{Code: AccessControlUnavailable, Message: "the server runs without owners"}
	case who.mode == fixed && (owners != "fixed" || facts["owner"] != who.owner):
		return &Error{Code: IdentityMismatch, Message: "the login is not bound to the expected owner"}
	case who.mode == admin && (facts["top"] != int64(1) || facts["owner-operator"] != int64(1)):
		return &Error{Code: OperatorRequired, Message: "the login is not an operator of owners"}
	case who.mode == scoped && facts["owner-operator"] == int64(1):
		return &Error{Code: IdentityMismatch, Message: "the login belongs to the operator; use the administrative client"}
	case who.mode == scoped && owners == "fixed":
		return &Error{Code: IdentityMismatch, Message: "the login belongs to one owner; name that owner as the fixed owner"}
	}
	return nil
}

func (c *Client) Close() error {
	return c.inner.Close()
}

func (c *Client) Do(ctx context.Context, arguments ...any) *redis.Cmd {
	return c.inner.Do(ctx, arguments...)
}

func (c *Client) String() string {
	return "eski.Client(" + c.inner.Options().Addr + ")"
}

func (c *Client) GoString() string {
	return c.String()
}

func (c *Client) Process(ctx context.Context, cmd redis.Cmder) error {
	if first, _, _ := names(cmd.Args()); c.identity.mode != ordinary && c.identity.mode != admin && (first == "watch" || first == "unwatch") {
		err := refused(first, refusedCommands[first])
		cmd.SetErr(err)
		return err
	}
	return c.inner.Process(ctx, cmd)
}

func (c *Client) Watch(ctx context.Context, action func(*redis.Tx) error, keys ...string) error {
	return translate(c.inner.Watch(ctx, action, keys...), true)
}

func (c *Client) PoolStats() *redis.PoolStats {
	return c.inner.PoolStats()
}

func (c *Client) subscribe(ctx context.Context, open func(context.Context, ...string) *redis.PubSub, names []string) (*redis.PubSub, error) {
	scope, ok, err := (&hook{identity: c.identity}).effective(ctx)
	switch {
	case err != nil:
		return nil, err
	case c.identity.mode == scoped:
		return nil, &Error{Code: Unsupported, Message: "a subscription needs a login with a fixed owner"}
	case ok && scope.Label != "":
		return nil, &Error{Code: Unsupported, Message: "a subscription runs at the label of its login"}
	case len(names) == 0:
		return nil, &Error{Code: Unsupported, Message: "a subscription names at least one channel"}
	}
	subscription := open(ctx, names...)
	if _, err := subscription.Receive(ctx); err != nil {
		_ = subscription.Close()
		return nil, translate(err, false)
	}
	return subscription, nil
}

func (c *Client) Subscribe(ctx context.Context, channels ...string) (*redis.PubSub, error) {
	return c.subscribe(ctx, c.inner.Subscribe, channels)
}

func (c *Client) PSubscribe(ctx context.Context, patterns ...string) (*redis.PubSub, error) {
	return c.subscribe(ctx, c.inner.PSubscribe, patterns)
}

func (c *Client) Documents() Documents {
	return Documents{c}
}

func (c *Client) Vectors() Vectors {
	return Vectors{c}
}

func (c *Client) Contexts() Contexts {
	return Contexts{c}
}

func (c *Client) Index(name string) Index {
	return Index{client: c, name: name}
}

func (c *Client) WhoAmI(ctx context.Context) (WhoAmI, error) {
	reply, err := c.Do(ctx, "LABEL", "WHOAMI").Result()
	if err != nil {
		return WhoAmI{}, err
	}
	facts := pairs(reply)
	return WhoAmI{Login: text(facts["login"]), Label: text(facts["marking"]), Trust: text(facts["trust"]), Owner: text(facts["owner"])}, nil
}
