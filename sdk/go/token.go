package eski

import (
	"encoding/hex"
	"regexp"
	"strconv"
	"strings"
	"time"
)

var audienceForm = regexp.MustCompile(`\A[\x21-\x7e]+\z`)

func TokenStatement(scope Scope, audience string, expires time.Time) ([]byte, error) {
	if err := scope.Validate(); err != nil {
		return nil, err
	}
	if scope.Label == "" {
		return nil, invalid("a token statement needs a label and at most an owner or shared")
	}
	if !audienceForm.MatchString(audience) {
		return nil, invalid("the audience of a token is malformed")
	}
	lines := []string{"eski-label-token 1", "marking " + scope.Label}
	if scope.Trust != "" {
		lines = append(lines, "trust "+scope.Trust)
	}
	lines = append(lines, "expires "+strconv.FormatInt(expires.UnixMilli(), 10), "audience "+audience)
	if scope.Owner != "" {
		lines = append(lines, "owner "+scope.Owner)
	} else if scope.Shared {
		lines = append(lines, "shared")
	}
	return []byte(strings.Join(lines, "\n")), nil
}

func EncodeToken(statement, signature []byte) (string, error) {
	if len(signature) != 64 {
		return "", invalid("an Ed25519 signature has 64 bytes")
	}
	return hex.EncodeToString(statement) + "." + hex.EncodeToString(signature), nil
}
