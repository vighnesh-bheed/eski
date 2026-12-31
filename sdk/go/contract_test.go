package eski_test

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/redis/go-redis/v9"
	eski "github.com/vighnesh-bheed/eski/sdk/go"
)

type settingsFile struct {
	Host        string            `json:"host"`
	Port        int               `json:"port"`
	PlainPort   int               `json:"plain_port"`
	Labelled    int               `json:"labelled_port"`
	ControlPort int               `json:"control_port"`
	Contract    string            `json:"contract"`
	Logins      map[string]string `json:"logins"`
	Tokens      map[string]any    `json:"tokens"`
}

type object = map[string]any

var settings settingsFile

func TestMain(m *testing.M) {
	raw, err := os.ReadFile(os.Getenv("ESKI_CONTRACT"))
	if err == nil {
		err = json.Unmarshal(raw, &settings)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "run the tests through sdk/contract/harness.py:", err)
		os.Exit(2)
	}
	os.Exit(m.Run())
}

func token(name, part string) string {
	return settings.Tokens[name].(object)[part].(string)
}

func control(t testing.TB, request string) {
	t.Helper()
	connection, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", settings.ControlPort))
	if err != nil {
		t.Fatal(err)
	}
	defer connection.Close()
	fmt.Fprintln(connection, request)
	answer, err := bufio.NewReader(connection).ReadString('\n')
	if err != nil || answer != "ok\n" {
		t.Fatalf("control %s: %q %v", request, answer, err)
	}
}

func options(step object) eski.Options {
	port := settings.Port
	switch step["server"] {
	case "plain":
		port = settings.PlainPort
	case "labelled":
		port = settings.Labelled
	}
	found := eski.Options{Addr: fmt.Sprintf("%s:%d", settings.Host, port)}
	if login, ok := step["login"].(string); ok {
		found.Username, found.Password = login, settings.Logins[login]
	}
	if password, ok := step["password"].(string); ok {
		found.Password = password
	}
	found.FixedOwner, _ = step["owner"].(string)
	found.Ordinary = step["mode"] == "ordinary"
	return found
}

type runner struct {
	*testing.T
	clients map[string]*eski.Client
	admins  map[string]*eski.Admin
	bound   map[string]eski.Scope
	saved   map[string]any
}

func (r *runner) resolve(value any) any {
	switch found := value.(type) {
	case object:
		if name, ok := found["$"].(string); ok {
			return r.saved[name]
		}
		if name, ok := found["$token"].(string); ok {
			return token(name, "token")
		}
		out := object{}
		for name, item := range found {
			out[name] = r.resolve(item)
		}
		return out
	case []any:
		out := make([]any, len(found))
		for at, item := range found {
			out[at] = r.resolve(item)
		}
		return out
	}
	return value
}

func (r *runner) scope(value any) eski.Scope {
	fields := r.resolve(value).(object)
	word := func(name string) string {
		found, present := fields[name].(string)
		if present && found == "" {
			return "\x00"
		}
		return found
	}
	shared, _ := fields["shared"].(bool)
	return eski.Scope{Owner: word("owner"), Shared: shared, Label: word("label"), Trust: word("trust"), Context: word("context"), Token: word("token")}
}

func plain(value any) any {
	if err, ok := value.(error); ok {
		return object{"$error": string(eski.CodeOf(err))}
	}
	if items, ok := value.([]any); ok {
		out := make([]any, len(items))
		for at, item := range items {
			out[at] = plain(item)
		}
		return out
	}
	encoded, _ := json.Marshal(value)
	var out any
	_ = json.Unmarshal(encoded, &out)
	return out
}

func matches(expected, actual any) bool {
	switch wanted := expected.(type) {
	case object:
		found, ok := actual.(object)
		for name, item := range wanted {
			given, present := found[name]
			ok = ok && present && matches(item, given)
		}
		return ok
	case []any:
		found, ok := actual.([]any)
		if !ok || len(found) != len(wanted) {
			return false
		}
		for at := range wanted {
			ok = ok && matches(wanted[at], found[at])
		}
		return ok
	case float64:
		found, ok := actual.(float64)
		return ok && math.Abs(found-wanted) <= 1e-5*math.Max(1, math.Abs(wanted))
	}
	return expected == actual
}

func (r *runner) steps(ctx context.Context, steps any) {
	for _, step := range steps.([]any) {
		r.step(ctx, step.(object))
	}
}

func (r *runner) step(ctx context.Context, step object) {
	r.Helper()
	actual, err := r.perform(ctx, step)
	if wanted, ok := step["error"].(string); ok {
		if string(eski.CodeOf(err)) != wanted {
			r.Fatalf("%v\nexpected error %s, got %v (%v)", step, wanted, err, actual)
		}
		return
	}
	if err != nil {
		r.Fatalf("%v\nunexpected error %v", step, err)
	}
	actual = plain(actual)
	if name, ok := step["save"].(string); ok {
		r.saved[name] = actual
	}
	expected, ok := step["expect"]
	if !ok {
		return
	}
	expected = r.resolve(expected)
	if given, ok := step["with"].(object); ok && given["order"] == "any" {
		key := func(value any) string {
			if entry, ok := value.(object); ok {
				return entry["key"].(string)
			}
			return value.(string)
		}
		for _, side := range []any{expected, actual} {
			items, ok := side.([]any)
			if !ok {
				items, _ = side.(object)["hits"].([]any)
			}
			sort.Slice(items, func(one, two int) bool { return key(items[one]) < key(items[two]) })
		}
	}
	if !matches(expected, actual) {
		r.Fatalf("%v\nexpected %v\nactual   %v", step, expected, actual)
	}
}

func (r *runner) perform(ctx context.Context, step object) (any, error) {
	switch step["do"] {
	case "control":
		control(r, step["request"].(string))
		return nil, nil
	case "sleep":
		time.Sleep(time.Duration(step["seconds"].(float64) * float64(time.Second)))
		return nil, nil
	case "open":
		client, err := eski.NewClient(options(step))
		if err != nil {
			return nil, err
		}
		r.Cleanup(func() { client.Close() })
		r.clients[step["as"].(string)] = client
		return client.Ping(ctx).Result()
	case "admin":
		client, err := eski.NewAdmin(options(step))
		if err != nil {
			return nil, err
		}
		r.Cleanup(func() { client.Close() })
		r.admins[step["as"].(string)] = client
		return client.Ping(ctx).Result()
	case "enter":
		inner, err := eski.WithScope(ctx, r.scope(step["scope"]))
		if err == nil && step["steps"] != nil {
			r.steps(inner, step["steps"])
		}
		return nil, err
	case "bind":
		scope := r.scope(step["scope"])
		_, err := eski.WithScope(ctx, scope)
		name := step["as"].(string)
		r.bound[name], r.clients[name] = scope, r.clients[step["on"].(string)]
		return nil, err
	}
	name := step["on"].(string)
	if operator, ok := r.admins[name]; ok {
		return r.administer(ctx, operator, step)
	}
	client := r.clients[name]
	if scope, ok := r.bound[name]; ok {
		var err error
		if ctx, err = eski.WithScope(ctx, scope); err != nil {
			return nil, err
		}
	}
	queue := func(pipe redis.Pipeliner) error {
		for _, command := range step["commands"].([]any) {
			pipe.Do(ctx, command.([]any)...)
		}
		return nil
	}
	results := func(cmds []redis.Cmder, err error) (any, error) {
		var reply redis.Error
		if err != nil && !errors.As(err, &reply) {
			return nil, err
		}
		out := make([]any, len(cmds))
		for at, cmd := range cmds {
			value, failed := cmd.(*redis.Cmd).Result()
			var typed *eski.Error
			if errors.As(failed, &typed) && len(cmds) == 1 {
				return nil, failed
			}
			if failed != nil && failed != redis.Nil {
				value = failed
			}
			out[at] = value
		}
		return out, nil
	}
	switch step["do"] {
	case "command":
		value, err := client.Do(ctx, step["args"].([]any)...).Result()
		if err == redis.Nil {
			return nil, nil
		}
		return value, err
	case "pipeline":
		return results(client.Pipelined(ctx, queue))
	case "transaction":
		return results(client.TxPipelined(ctx, queue))
	case "watch":
		var cmds []redis.Cmder
		var keys []string
		for _, key := range step["keys"].([]any) {
			keys = append(keys, key.(string))
		}
		err := client.Watch(ctx, func(tx *redis.Tx) error {
			for _, command := range step["during"].([]any) {
				if err := client.Do(ctx, command.([]any)...).Err(); err != nil {
					return err
				}
			}
			var err error
			cmds, err = tx.TxPipelined(ctx, queue)
			return err
		}, keys...)
		if err != nil {
			return nil, err
		}
		return results(cmds, nil)
	case "interleave":
		return nil, r.interleave(ctx, client, step)
	}
	return r.call(ctx, client, step["api"].(string), r.resolve(step["with"]).(object))
}

func (r *runner) interleave(ctx context.Context, client *eski.Client, step object) error {
	var group sync.WaitGroup
	failures := make(chan error, 8)
	shared, _ := step["shared_keys"].(float64)
	for _, value := range step["scopes"].([]any) {
		scope := r.scope(value)
		group.Go(func() {
			inner, err := eski.WithScope(ctx, scope)
			for turn := 0; err == nil && turn < int(step["rounds"].(float64)); turn++ {
				key, mark := fmt.Sprintf("k:%d", turn), fmt.Sprintf("%s-%d", scope.Owner, turn)
				var read *redis.StringCmd
				var size *redis.IntCmd
				if err = client.Set(inner, key, mark, 0).Err(); err == nil {
					_, err = client.TxPipelined(inner, func(pipe redis.Pipeliner) error {
						read, size = pipe.Get(inner, key), pipe.DBSize(inner)
						return nil
					})
				}
				if err == nil && (read.Val() != mark || size.Val() != int64(turn+1+int(shared))) {
					err = fmt.Errorf("%s read %q of %d", mark, read.Val(), size.Val())
				}
			}
			failures <- err
		})
	}
	group.Wait()
	close(failures)
	var found []error
	for err := range failures {
		found = append(found, err)
	}
	return errors.Join(found...)
}

func (r *runner) administer(ctx context.Context, operator *eski.Admin, step object) (any, error) {
	given, _ := step["with"].(object)
	owner, _ := given["owner"].(string)
	switch step["api"] {
	case "list_owners":
		owners := []any{}
		for owner, err := range operator.ListOwners(ctx) {
			if err != nil {
				return nil, err
			}
			owners = append(owners, owner)
		}
		return owners, nil
	case "owner_info":
		found, err := operator.OwnerInfo(ctx, owner)
		return object{"keys": found.Keys}, err
	case "forget_owner":
		found, err := operator.ForgetOwner(ctx, owner)
		return object{"keys": found.Keys}, err
	}
	return true, operator.SetOwnerQuota(ctx, owner, int64(given["bytes"].(float64)))
}

func vector(value any) []float32 {
	var out []float32
	for _, item := range value.([]any) {
		out = append(out, float32(item.(float64)))
	}
	return out
}

func optional(value string) any {
	if value == "" {
		return nil
	}
	return value
}

func found(result eski.SearchResult, err error) (any, error) {
	hits := []any{}
	for _, hit := range result.Hits {
		entry := object{"key": hit.Key, "fields": hit.Fields}
		if hit.Score != nil {
			entry["score"] = *hit.Score
		}
		if hit.Distance != nil {
			entry["distance"] = *hit.Distance
		}
		hits = append(hits, entry)
	}
	return object{"total": result.Total, "hits": hits}, err
}

func (r *runner) call(ctx context.Context, client *eski.Client, api string, given object) (any, error) {
	word := func(name string) string { value, _ := given[name].(string); return value }
	count, _ := given["count"].(float64)
	search := eski.SearchOptions{Count: int(count), MatchAll: given["match"] == "all", Filter: word("filter")}
	switch api {
	case "documents.put":
		return true, client.Documents().Put(ctx, word("key"), given["value"])
	case "documents.get":
		var document any
		_, err := client.Documents().Get(ctx, word("key"), &document)
		return document, err
	case "documents.delete":
		return client.Documents().Delete(ctx, word("key"))
	case "vectors.add":
		return client.Vectors().Add(ctx, word("set"), word("id"), vector(given["vector"]), given["attributes"])
	case "vectors.similar":
		matches, err := client.Vectors().Similar(ctx, word("set"), vector(given["vector"]), int(count), word("filter"))
		out := []any{}
		for _, match := range matches {
			out = append(out, object{"id": match.ID, "score": match.Score, "attributes": match.Attributes})
		}
		return out, err
	case "vectors.remove":
		return client.Vectors().Remove(ctx, word("set"), word("id"))
	case "vectors.count":
		return client.Vectors().Count(ctx, word("set"))
	case "contexts.create":
		return client.Contexts().Create(ctx)
	case "contexts.info":
		info, err := client.Contexts().Info(ctx, word("handle"))
		return object{"label": info.Label, "trust": info.Trust, "owner": info.Owner}, err
	case "contexts.drop":
		return true, client.Contexts().Drop(ctx, word("handle"))
	case "index.create":
		var fields []eski.Field
		for _, value := range given["fields"].([]any) {
			item := value.(object)
			dimensions, _ := item["dimensions"].(float64)
			fields = append(fields, eski.Field{Name: item["name"].(string), Type: item["type"].(string), Dimensions: int(dimensions)})
		}
		return true, client.Index(word("index")).Create(ctx, word("prefix"), fields...)
	case "index.text":
		return found(client.Index(word("index")).Text(ctx, word("text"), search))
	case "index.nearest":
		return found(client.Index(word("index")).Nearest(ctx, word("field"), vector(given["vector"]), search))
	case "index.hybrid":
		return found(client.Index(word("index")).Hybrid(ctx, word("text"), word("field"), vector(given["vector"]), search))
	case "provenance":
		source, exists, err := client.Provenance(ctx, word("key"))
		if err != nil || !exists {
			return nil, err
		}
		return object{"label": source.Label, "trust": optional(source.Trust), "owner": optional(source.Owner), "shared": source.Shared}, nil
	case "whoami":
		who, err := client.WhoAmI(ctx)
		return object{"login": who.Login, "label": who.Label, "trust": who.Trust, "owner": optional(who.Owner)}, err
	}
	return nil, errors.New("unknown call " + api)
}

func TestContract(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join(settings.Contract, "cases.json"))
	if err != nil {
		t.Fatal(err)
	}
	var file struct {
		Cases []struct {
			Name  string `json:"name"`
			Steps []any  `json:"steps"`
		} `json:"cases"`
	}
	if err := json.Unmarshal(raw, &file); err != nil {
		t.Fatal(err)
	}
	for _, entry := range file.Cases {
		t.Run(strings.ReplaceAll(entry.Name, " ", "-"), func(t *testing.T) {
			control(t, "reset")
			run := &runner{t, map[string]*eski.Client{}, map[string]*eski.Admin{}, map[string]eski.Scope{}, map[string]any{}}
			run.steps(context.Background(), entry.Steps)
		})
	}
}
