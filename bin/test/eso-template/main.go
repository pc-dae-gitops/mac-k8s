// Renders an ExternalSecret's templateFrom literal, with target Data, as External Secrets Operator v0.12.1 does, for
// bin/ci-commit-status.sh: text/template with missingkey=error and sprig's functions, the YAML it renders unmarshalled
// into the Secret's data. ESO's own functions, e.g. pkcs12key and toYaml, aren't here, the literals don't use them.
// Usage: go run ./bin/test/eso-template <literal file> <data JSON file>, the data is the Vault key's fields as strings.
// Prints the Secret's data as JSON, keys sorted.
package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"text/template"

	"github.com/Masterminds/sprig/v3"
	"sigs.k8s.io/yaml"
)

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: eso-template <literal file> <data JSON file>")
		os.Exit(2)
	}
	if err := run(os.Args[1], os.Args[2]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(literalFile, dataFile string) error {
	literal, err := os.ReadFile(literalFile)
	if err != nil {
		return err
	}
	raw, err := os.ReadFile(dataFile)
	if err != nil {
		return err
	}
	data := map[string]string{}
	if err := json.Unmarshal(raw, &data); err != nil {
		return fmt.Errorf("data: %w", err)
	}
	funcs := sprig.TxtFuncMap()
	delete(funcs, "env")
	delete(funcs, "expandenv")
	tpl, err := template.New("literal").Option("missingkey=error").Funcs(funcs).Parse(string(literal))
	if err != nil {
		return fmt.Errorf("unable to parse template: %w", err)
	}
	var out bytes.Buffer
	if err := tpl.Execute(&out, data); err != nil {
		return fmt.Errorf("unable to execute template: %w", err)
	}
	secret := map[string]string{}
	if err := yaml.Unmarshal(out.Bytes(), &secret); err != nil {
		return fmt.Errorf("could not unmarshal template to 'map[string][]byte': %w", err)
	}
	encoded, err := json.Marshal(secret)
	if err != nil {
		return err
	}
	fmt.Println(string(encoded))
	return nil
}
