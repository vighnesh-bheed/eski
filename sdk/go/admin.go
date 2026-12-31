package eski

import (
	"context"
	"iter"
)

type Admin struct {
	*Client
}

type Forgotten struct {
	Keys, Elements, Bytes, Sequence int64
}

type OwnerInfo struct {
	Keys, Elements, Bytes, Quota int64
}

func NewAdmin(options Options) (*Admin, error) {
	if options.Username == "" || options.Ordinary || options.FixedOwner != "" {
		return nil, &Error{Code: Unsupported, Message: "an administrative client takes the credentials of an operator only"}
	}
	return &Admin{open(options, identity{mode: admin})}, nil
}

func (a *Admin) ForgetOwner(ctx context.Context, owner string) (Forgotten, error) {
	reply, err := a.Do(ctx, "OWNERS", "FORGET", owner).Result()
	if err != nil {
		return Forgotten{}, err
	}
	facts := pairs(reply)
	return Forgotten{number(facts["keys"]), number(facts["elements"]), number(facts["bytes"]), number(facts["sequence"])}, nil
}

func (a *Admin) OwnerInfo(ctx context.Context, owner string) (OwnerInfo, error) {
	reply, err := a.Do(ctx, "OWNERS", "INFO", owner).Result()
	if err != nil {
		return OwnerInfo{}, err
	}
	facts := pairs(reply)
	return OwnerInfo{number(facts["keys"]), number(facts["elements"]), number(facts["bytes"]), number(facts["quota"])}, nil
}

func (a *Admin) ListOwners(ctx context.Context) iter.Seq2[string, error] {
	return func(yield func(string, error) bool) {
		for cursor := "0"; ; {
			reply, err := a.Do(ctx, "OWNERS", "LIST", cursor).Slice()
			if err == nil && len(reply) != 2 {
				err = &Error{Code: ServerError, Message: "the reply has an unexpected form"}
			}
			if err != nil {
				yield("", err)
				return
			}
			owners, _ := reply[1].([]any)
			for _, owner := range owners {
				if !yield(text(owner), nil) {
					return
				}
			}
			if cursor = text(reply[0]); cursor == "0" {
				return
			}
		}
	}
}

func (a *Admin) SetOwnerQuota(ctx context.Context, owner string, bytes int64) error {
	return a.Do(ctx, "OWNERS", "QUOTA", owner, "LIMIT", bytes).Err()
}
