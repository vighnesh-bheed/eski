package eski_test

import (
	"context"
	"fmt"
	"log"

	eski "github.com/vighnesh-bheed/eski/sdk/go"
)

func Example() {
	db, err := eski.NewClient(eski.Options{
		Addr: fmt.Sprintf("%s:%d", settings.Host, settings.Port), Username: "pooled", Password: settings.Logins["pooled"],
	})
	if err != nil {
		log.Fatal(err)
	}
	defer db.Close()

	alice, err := eski.WithScope(context.Background(), eski.Scope{Label: "INTERNAL", Owner: "alice"})
	if err != nil {
		log.Fatal(err)
	}
	bob, err := eski.WithScope(context.Background(), eski.Scope{Label: "INTERNAL", Owner: "bob"})
	if err != nil {
		log.Fatal(err)
	}

	db.Set(alice, "example", "refund the lamp", 0)
	fmt.Println(db.Get(alice, "example").Val())
	fmt.Println(db.Exists(bob, "example").Val())
	fmt.Println(eski.CodeOf(db.Get(context.Background(), "example").Err()))
	db.Del(alice, "example")
}
