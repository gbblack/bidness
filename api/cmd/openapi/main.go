// Command openapi writes the API spec to a file without starting the server
// or the database.
//
//	go run ./cmd/openapi -out openapi.json
//	go run ./cmd/openapi -out openapi.yaml
package main

import (
	"flag"
	"log"
	"os"
	"path/filepath"
	"strings"

	"api/server"
)

func main() {
	out := flag.String("out", "openapi.json", "output file (.json or .yaml)")
	flag.Parse()

	spec := server.OpenAPI()

	var (
		content []byte
		err     error
	)
	switch strings.ToLower(filepath.Ext(*out)) {
	case ".yaml", ".yml":
		content, err = spec.YAML()
	default:
		content, err = spec.MarshalJSON()
	}
	if err != nil {
		log.Fatalf("encode spec: %v", err)
	}

	if err := os.WriteFile(*out, content, 0o644); err != nil {
		log.Fatalf("write %s: %v", *out, err)
	}
}
