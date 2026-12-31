package eski

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"math"
	"regexp"
	"strconv"
	"strings"

	"github.com/redis/go-redis/v9"
)

type Hit struct {
	Key      string
	Fields   map[string]any
	Score    *float64
	Distance *float64
}

type SearchResult struct {
	Total int64
	Hits  []Hit
}

type VectorMatch struct {
	ID         string
	Score      float64
	Attributes json.RawMessage
}

type Provenance struct {
	Label  string
	Trust  string
	Owner  string
	Shared bool
}

type WhoAmI struct {
	Login, Label, Trust, Owner string
}

type ContextInfo struct {
	Label, Trust, Owner string
}

type Field struct {
	Name       string
	Type       string
	Path       string
	Dimensions int
	Metric     string
	Algorithm  string
	Options    []string
}

type SearchOptions struct {
	Count    int
	MatchAll bool
	Filter   string
	Fields   []string
}

type (
	Documents struct{ client *Client }
	Vectors   struct{ client *Client }
	Contexts  struct{ client *Client }
	Index     struct {
		client *Client
		name   string
	}
)

var provenanceForm = regexp.MustCompile(`\A([^;]*?)(?:;(.*?))?(?: OWNER (\S+)|( SHARED))?\z`)

func text(value any) string {
	switch found := value.(type) {
	case nil:
		return ""
	case string:
		return found
	}
	return fmt.Sprint(value)
}

func number(value any) int64 {
	found, _ := value.(int64)
	return found
}

func pairs(reply any) map[string]any {
	found := map[string]any{}
	items, _ := reply.([]any)
	for at := 0; at+1 < len(items); at += 2 {
		found[text(items[at])] = items[at+1]
	}
	return found
}

func blob(vector []float32) []byte {
	out := make([]byte, 0, len(vector)*4)
	for _, value := range vector {
		out = binary.LittleEndian.AppendUint32(out, math.Float32bits(value))
	}
	return out
}

func absent(err error) error {
	if err == redis.Nil {
		return nil
	}
	return err
}

func (d Documents) Put(ctx context.Context, key string, document any) error {
	encoded, err := json.Marshal(document)
	if err != nil {
		return err
	}
	return d.client.Do(ctx, "JSON.SET", key, "$", encoded).Err()
}

func (d Documents) Get(ctx context.Context, key string, into any) (bool, error) {
	encoded, err := d.client.Do(ctx, "JSON.GET", key).Text()
	if err != nil {
		return false, absent(err)
	}
	return true, json.Unmarshal([]byte(encoded), into)
}

func (d Documents) Delete(ctx context.Context, key string) (bool, error) {
	count, err := d.client.Do(ctx, "JSON.DEL", key).Int64()
	return count > 0, err
}

func (v Vectors) Add(ctx context.Context, name, id string, vector []float32, attributes any) (bool, error) {
	arguments := []any{"VADD", name, "FP32", blob(vector), id}
	if attributes != nil {
		encoded, err := json.Marshal(attributes)
		if err != nil {
			return false, err
		}
		arguments = append(arguments, "SETATTR", encoded)
	}
	added, err := v.client.Do(ctx, arguments...).Int64()
	return added > 0, err
}

func (v Vectors) Similar(ctx context.Context, name string, vector []float32, count int, filter string) ([]VectorMatch, error) {
	arguments := []any{"VSIM", name, "FP32", blob(vector), "WITHSCORES", "WITHATTRIBS", "COUNT", count}
	if filter != "" {
		arguments = append(arguments, "FILTER", filter)
	}
	reply, err := v.client.Do(ctx, arguments...).Slice()
	if err != nil {
		return nil, err
	}
	matches := make([]VectorMatch, 0, len(reply)/3)
	for at := 0; at+2 < len(reply); at += 3 {
		score, err := strconv.ParseFloat(text(reply[at+1]), 64)
		if err != nil {
			return nil, err
		}
		match := VectorMatch{ID: text(reply[at]), Score: score}
		if reply[at+2] != nil {
			match.Attributes = json.RawMessage(text(reply[at+2]))
		}
		matches = append(matches, match)
	}
	return matches, nil
}

func (v Vectors) Remove(ctx context.Context, name, id string) (bool, error) {
	removed, err := v.client.Do(ctx, "VREM", name, id).Int64()
	return removed > 0, err
}

func (v Vectors) Count(ctx context.Context, name string) (int64, error) {
	return v.client.Do(ctx, "VCARD", name).Int64()
}

func (c Contexts) Create(ctx context.Context) (string, error) {
	return c.client.Do(context.WithValue(ctx, contextsKey{}, true), "CONTEXT", "CREATE").Text()
}

func (c Contexts) Info(ctx context.Context, handle string) (ContextInfo, error) {
	reply, err := c.client.Do(ctx, "CONTEXT", "INFO", handle).Result()
	if err != nil {
		return ContextInfo{}, err
	}
	facts := pairs(reply)
	return ContextInfo{text(facts["marking"]), text(facts["trust"]), text(facts["owner"])}, nil
}

func (c Contexts) Drop(ctx context.Context, handle string) error {
	return c.client.Do(context.WithValue(ctx, contextsKey{}, true), "CONTEXT", "DROP", handle).Err()
}

func (c *Client) Provenance(ctx context.Context, key string) (Provenance, bool, error) {
	reply, err := c.Do(ctx, "LABEL", "OF", key).Text()
	if err != nil {
		return Provenance{}, false, absent(err)
	}
	found := provenanceForm.FindStringSubmatch(reply)
	if found == nil {
		return Provenance{}, false, &Error{Code: ServerError, Message: "the reply has an unexpected form"}
	}
	return Provenance{Label: found[1], Trust: found[2], Owner: found[3], Shared: found[4] != ""}, true, nil
}

func (i Index) Create(ctx context.Context, prefix string, fields ...Field) error {
	arguments := []any{"FT.CREATE", i.name, "ON", "JSON", "PREFIX", 1, prefix, "SCHEMA"}
	for _, field := range fields {
		path := field.Path
		if path == "" {
			path = "$." + field.Name
		}
		arguments = append(arguments, path, "AS", field.Name, strings.ToUpper(field.Type))
		if strings.EqualFold(field.Type, "vector") {
			algorithm, metric := field.Algorithm, field.Metric
			if algorithm == "" {
				algorithm = "FLAT"
			}
			if metric == "" {
				metric = "COSINE"
			}
			arguments = append(arguments, algorithm, 6, "TYPE", "FLOAT32", "DIM", field.Dimensions, "DISTANCE_METRIC", metric)
		}
		for _, option := range field.Options {
			arguments = append(arguments, option)
		}
	}
	return i.client.Do(ctx, arguments...).Err()
}

func (i Index) Drop(ctx context.Context) error {
	return i.client.Do(ctx, "FT.DROPINDEX", i.name).Err()
}

func separator(letter rune) bool {
	return letter < 128 && letter != '_' && (letter < '0' || letter > '9' && letter < 'A' || letter > 'Z' && letter < 'a' || letter > 'z')
}

func (o SearchOptions) query(words string) string {
	joint := "|"
	if o.MatchAll {
		joint = " "
	}
	found := strings.FieldsFunc(words, separator)
	for at, word := range found {
		if strings.Trim(word, "_") == "" || strings.EqualFold(word, "ismissing") {
			found[at] = `"` + word + `"`
		}
	}
	query := strings.Join(found, joint)
	if query == "" {
		return ""
	}
	if o.Filter != "" {
		return "(" + o.Filter + ") (" + query + ")"
	}
	return "(" + query + ")"
}

func (o SearchOptions) count() int {
	if o.Count == 0 {
		return 10
	}
	return o.Count
}

func (o SearchOptions) returned(extra ...string) []any {
	if o.Fields == nil {
		return nil
	}
	arguments := []any{"RETURN", len(o.Fields) + len(extra)}
	for _, name := range append(append([]string{}, o.Fields...), extra...) {
		arguments = append(arguments, name)
	}
	return arguments
}

func hit(key string, reply any) (Hit, error) {
	fields := pairs(reply)
	found := Hit{Key: key, Fields: map[string]any{}}
	if document, ok := fields["$"]; ok {
		if json.Unmarshal([]byte(text(document)), &found.Fields) != nil {
			found.Fields = map[string]any{"$": document}
		}
		delete(fields, "$")
	}
	for name, into := range map[string]**float64{"__distance": &found.Distance, "__score": &found.Score} {
		if value, ok := fields[name]; ok {
			measured, err := strconv.ParseFloat(text(value), 64)
			if err != nil {
				return Hit{}, err
			}
			*into = &measured
			delete(fields, name)
		}
	}
	if name, ok := fields["__key"]; ok && key == "" {
		found.Key = text(name)
		delete(fields, "__key")
	}
	for name, value := range fields {
		found.Fields[name] = value
	}
	return found, nil
}

func (i Index) search(ctx context.Context, scores bool, arguments []any) (SearchResult, error) {
	reply, err := i.client.Do(ctx, arguments...).Slice()
	if err != nil {
		return SearchResult{}, err
	}
	width := 2
	if scores {
		width = 3
	}
	if len(reply) == 0 || (len(reply)-1)%width != 0 {
		return SearchResult{}, &Error{Code: ServerError, Message: "the reply has an unexpected form"}
	}
	result := SearchResult{Total: number(reply[0])}
	for at := 1; at < len(reply); at += width {
		found, err := hit(text(reply[at]), reply[at+width-1])
		if err != nil {
			return SearchResult{}, err
		}
		if scores {
			score, err := strconv.ParseFloat(text(reply[at+1]), 64)
			if err != nil {
				return SearchResult{}, err
			}
			found.Score = &score
		}
		result.Hits = append(result.Hits, found)
	}
	return result, nil
}

func (i Index) Text(ctx context.Context, words string, options SearchOptions) (SearchResult, error) {
	query := options.query(words)
	if query == "" {
		return SearchResult{}, nil
	}
	arguments := append([]any{"FT.SEARCH", i.name, query, "WITHSCORES"}, options.returned()...)
	return i.search(ctx, true, append(arguments, "LIMIT", 0, options.count(), "DIALECT", 2))
}

func (i Index) Nearest(ctx context.Context, field string, vector []float32, options SearchOptions) (SearchResult, error) {
	filter := options.Filter
	if filter == "" {
		filter = "*"
	}
	query := fmt.Sprintf("(%s)=>[KNN %d @%s $vector AS __distance]", filter, options.count(), field)
	arguments := append([]any{"FT.SEARCH", i.name, query, "SORTBY", "__distance"}, options.returned("__distance")...)
	return i.search(ctx, false, append(arguments, "LIMIT", 0, options.count(), "PARAMS", 2, "vector", blob(vector), "DIALECT", 2))
}

func (i Index) Hybrid(ctx context.Context, words, field string, vector []float32, options SearchOptions) (SearchResult, error) {
	query := options.query(words)
	if query == "" {
		return i.Nearest(ctx, field, vector, options)
	}
	arguments := []any{"FT.HYBRID", i.name, "SEARCH", query, "VSIM", "@" + field, "$vector", "KNN", 2, "K", options.count()}
	if options.Filter != "" {
		arguments = append(arguments, "FILTER", options.Filter)
	}
	loaded := []any{"@__key", "@__score"}
	if options.Fields == nil {
		loaded = append(loaded, "@$")
	}
	for _, name := range options.Fields {
		loaded = append(loaded, "@"+name)
	}
	arguments = append(append(arguments, "COMBINE", "RRF", 2, "CONSTANT", 60, "LOAD", len(loaded)), loaded...)
	reply, err := i.client.Do(ctx, append(arguments, "LIMIT", 0, options.count(), "PARAMS", 2, "vector", blob(vector))...).Result()
	if err != nil {
		return SearchResult{}, err
	}
	facts := pairs(reply)
	rows, ok := facts["results"].([]any)
	if !ok {
		return SearchResult{}, &Error{Code: ServerError, Message: "the reply has an unexpected form"}
	}
	result := SearchResult{Total: number(facts["total_results"])}
	for _, row := range rows {
		found, err := hit("", row)
		if err != nil {
			return SearchResult{}, err
		}
		result.Hits = append(result.Hits, found)
	}
	return result, nil
}
