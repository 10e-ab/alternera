// Command alternera is the command-line client for an Alternera install:
// it moves configuration between installs (export, import) and scripts a
// setup (apply), speaking only the install's HTTP APIs.
package main

import (
	"os"

	"github.com/10e-ab/alternera_proxy/cli/internal/cmd"
)

func main() {
	os.Exit(cmd.Execute(os.Args[1:]))
}
