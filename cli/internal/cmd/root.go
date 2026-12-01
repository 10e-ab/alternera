// Package cmd holds the CLI's commands.
package cmd

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"regexp"
	"sort"
	"strings"
	"text/tabwriter"

	"github.com/spf13/cobra"
	"golang.org/x/term"
	"gopkg.in/yaml.v3"

	"github.com/10e-ab/alternera_proxy/cli/internal/client"
	"github.com/10e-ab/alternera_proxy/cli/internal/config"
)

// Exit codes.
const (
	exitOK          = 0
	exitRefused     = 1 // the install refused, or the import's preview is invalid
	exitUsage       = 2
	exitUnreachable = 3 // no answer, or the key itself was refused
)

// usageError marks a mistake in how the command was called.
type usageError struct{ msg string }

func (e usageError) Error() string { return e.msg }

func usagef(format string, args ...any) error { return usageError{fmt.Sprintf(format, args...)} }

// app is what every command shares: the global flags and, once asked for,
// the resolved context and client.
type app struct {
	contextName string
	tenantFlag  string
	output      string
	yes         bool

	stdout io.Writer
	stderr io.Writer
	stdin  io.Reader
	lines  *bufio.Reader // stdin, read line by line; one for every prompt

	cfg      *config.Config
	ctx      config.Context
	cli      *client.Client
	tenantID string
}

// Execute runs the CLI and returns its exit code.
func Execute(args []string) int {
	return run(args, os.Stdout, os.Stderr, os.Stdin)
}

func run(args []string, stdout, stderr io.Writer, stdin io.Reader) int {
	a := &app{stdout: stdout, stderr: stderr, stdin: stdin}
	root := a.rootCommand()
	markUsageErrors(root)
	root.SetArgs(args)
	root.SetOut(a.stdout)
	root.SetErr(a.stderr)

	err := root.Execute()
	if err == nil {
		return exitOK
	}
	fmt.Fprintln(a.stderr, "error:", err)

	var usage usageError
	var unreachable *client.Unreachable
	var apiErr *client.APIError
	switch {
	case errors.As(err, &usage):
		return exitUsage
	case errors.As(err, &unreachable):
		return exitUnreachable
	case client.IsAuth(err):
		fmt.Fprintln(a.stderr, "hint: the API key was refused; sign in again with `alternera login`")
		return exitUnreachable
	case errors.As(err, &apiErr):
		return exitRefused
	// What cobra refuses before a command runs, untyped.
	case strings.HasPrefix(err.Error(), "unknown command"),
		strings.HasPrefix(err.Error(), "required flag"):
		return exitUsage
	default:
		return exitRefused
	}
}

// markUsageErrors types cobra's argument and flag errors as usage errors,
// so the exit code does not hang on their wording.
func markUsageErrors(c *cobra.Command) {
	c.SetFlagErrorFunc(func(_ *cobra.Command, err error) error { return usageError{err.Error()} })
	if check := c.Args; check != nil {
		c.Args = func(cmd *cobra.Command, args []string) error {
			if err := check(cmd, args); err != nil {
				return usageError{err.Error()}
			}
			return nil
		}
	}
	// A group (`tenants`, `vars` ...) runs nothing itself: cobra printed its
	// help and exited 0 for a subcommand it does not have, so a misspelt
	// step in a setup script passed. Called bare it still prints its help.
	if c.HasParent() && c.HasSubCommands() && !c.Runnable() {
		c.RunE = func(cmd *cobra.Command, args []string) error {
			if len(args) > 0 {
				return usagef("unknown command %q for %q", args[0], cmd.CommandPath())
			}
			return cmd.Help()
		}
	}
	for _, sub := range c.Commands() {
		markUsageErrors(sub)
	}
}

func (a *app) rootCommand() *cobra.Command {
	root := &cobra.Command{
		Use:   "alternera",
		Short: "Move and script the configuration of Alternera installs",
		Long: `alternera talks to an Alternera install over its HTTP APIs, locally or
remotely: export a tenant's configuration and import it elsewhere, script a
setup with apply, and work with tenants, sites, users, environments,
variables, certificates, auth profiles, trusted issuers, stores, triggers,
API definitions and their releases, pipelines, tests and tenant settings.
Every kind has list and get; save -f creates or changes one by name, so a
setup script is safe to run again.

Start with:
  alternera context add local --url http://localhost:4000
  alternera login`,
		SilenceUsage:  true,
		SilenceErrors: true,
	}
	root.PersistentFlags().StringVar(&a.contextName, "context", "", "context to use (default: the current one)")
	root.PersistentFlags().StringVarP(&a.tenantFlag, "tenant", "t", "", "tenant by name, slug or id (default: the context's)")
	root.PersistentFlags().StringVarP(&a.output, "output", "o", "table", "output: table, json or yaml")
	root.PersistentFlags().BoolVarP(&a.yes, "yes", "y", false, "do not ask for confirmation")

	root.AddCommand(
		a.versionCommand(),
		a.contextCommand(),
		a.loginCommand(),
		a.tenantsCommand(),
		a.usersCommand(),
		a.apiKeysCommand(),
		a.membersCommand(),
		a.varsCommand(),
		a.releasesCommand(),
		a.exportCommand(),
		a.importCommand(),
		a.applyCommand(),
		a.settingsCommand(),
	)
	for _, r := range resources {
		c := a.resourceCommand(r)
		if r.use == "apis" {
			a.apiCommands(c)
		}
		root.AddCommand(c)
	}
	for _, r := range toolResources {
		root.AddCommand(a.toolResourceCommand(r))
	}
	return root
}

// client resolves the context once and returns its client.
func (a *app) client() (*client.Client, error) {
	if a.cli != nil {
		return a.cli, nil
	}
	cfg, err := config.Load()
	if err != nil {
		return nil, err
	}
	ctx, err := cfg.Resolve(a.contextName)
	if err != nil {
		return nil, usageError{err.Error()}
	}
	a.cfg, a.ctx = cfg, ctx
	a.cli = client.New(ctx.URL, ctx.Token)
	return a.cli, nil
}

var uuidRE = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)

// tenant resolves --tenant (else the context's) to an id.
func (a *app) tenant() (string, error) {
	if a.tenantID != "" {
		return a.tenantID, nil
	}
	c, err := a.client()
	if err != nil {
		return "", err
	}
	ref := a.tenantFlag
	if ref == "" {
		ref = a.ctx.Tenant
	}
	if ref == "" {
		return "", usagef("no tenant: pass --tenant, or set one on the context")
	}
	id, err := findTenant(c, ref)
	if err != nil {
		return "", err
	}
	a.tenantID = id
	return id, nil
}

// findTenant finds a tenant by id, slug or name among those the key sees.
func findTenant(c *client.Client, ref string) (string, error) {
	if uuidRE.MatchString(ref) {
		return strings.ToLower(ref), nil
	}
	rows, err := c.List("/tenants", nil)
	if err != nil {
		return "", err
	}
	var found []string
	for _, r := range rows {
		if r.Attributes["slug"] == ref || r.Attributes["name"] == ref {
			found = append(found, r.ID)
		}
	}
	switch len(found) {
	case 1:
		return found[0], nil
	case 0:
		return "", fmt.Errorf("no tenant %q that this key can see", ref)
	default:
		return "", fmt.Errorf("more than one tenant is called %q; give its id", ref)
	}
}

// ---- Output ------------------------------------------------------------------

// print writes rows as a table of `columns`, or the whole rows as JSON or YAML.
func (a *app) print(rows []map[string]any, columns []string) error {
	switch a.output {
	case "json":
		return a.printJSON(rows)
	case "yaml":
		return a.printYAML(rows)
	case "table", "":
		w := tabwriter.NewWriter(a.stdout, 0, 2, 2, ' ', 0)
		fmt.Fprintln(w, strings.ToUpper(strings.Join(columns, "\t")))
		for _, row := range rows {
			cells := make([]string, len(columns))
			for i, col := range columns {
				cells[i] = truncate(cell(row[col]), 60)
			}
			fmt.Fprintln(w, strings.Join(cells, "\t"))
		}
		return w.Flush()
	default:
		return usagef("unknown output %q: use table, json or yaml", a.output)
	}
}

// printOne writes one record: YAML unless JSON was asked for.
func (a *app) printOne(v any) error {
	if a.output == "json" {
		return a.printJSON(v)
	}
	return a.printYAML(v)
}

func (a *app) printJSON(v any) error {
	enc := json.NewEncoder(a.stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(v)
}

func (a *app) printYAML(v any) error {
	enc := yaml.NewEncoder(a.stdout)
	enc.SetIndent(2)
	defer enc.Close()
	return enc.Encode(v)
}

func cell(v any) string {
	switch x := v.(type) {
	case nil:
		return "-"
	case []any:
		parts := make([]string, len(x))
		for i, e := range x {
			parts[i] = cell(e)
		}
		return strings.Join(parts, ",")
	case map[string]any:
		keys := make([]string, 0, len(x))
		for k := range x {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		return strings.Join(keys, ",")
	case float64:
		if x == float64(int64(x)) {
			return fmt.Sprint(int64(x))
		}
		return fmt.Sprint(x)
	default:
		return fmt.Sprint(x)
	}
}

// ---- Prompts -----------------------------------------------------------------

func (a *app) interactive() bool {
	f, ok := a.stdin.(*os.File)
	return ok && term.IsTerminal(int(f.Fd()))
}

// confirm asks a yes/no question; --yes answers it, and without a terminal
// the answer is no, so nothing is changed unseen.
func (a *app) confirm(question string) (bool, error) {
	if a.yes {
		return true, nil
	}
	if !a.interactive() {
		return false, usagef("%s: refusing without a terminal; pass --yes", question)
	}
	fmt.Fprintf(a.stderr, "%s [y/N] ", question)
	line, err := a.readLine()
	if err != nil && line == "" {
		return false, nil
	}
	answer := strings.ToLower(strings.TrimSpace(line))
	return answer == "y" || answer == "yes", nil
}

// readLine reads the next line of stdin through one buffered reader: a
// reader per prompt would drop what it read ahead of its line.
func (a *app) readLine() (string, error) {
	if a.lines == nil {
		a.lines = bufio.NewReader(a.stdin)
	}
	return a.lines.ReadString('\n')
}

func (a *app) prompt(label string) (string, error) {
	fmt.Fprintf(a.stderr, "%s: ", label)
	line, err := a.readLine()
	if err != nil && line == "" {
		return "", fmt.Errorf("reading %s: %w", label, err)
	}
	return strings.TrimSpace(line), nil
}

func (a *app) promptSecret(label string) (string, error) {
	f, ok := a.stdin.(*os.File)
	if !ok || !term.IsTerminal(int(f.Fd())) {
		return "", usagef("%s is needed and there is no terminal to ask on", label)
	}
	fmt.Fprintf(a.stderr, "%s: ", label)
	data, err := term.ReadPassword(int(f.Fd()))
	fmt.Fprintln(a.stderr)
	if err != nil {
		return "", err
	}
	return string(data), nil
}

// message renders an error or warning the install sent: text as it is, a
// map by its message and what it is about.
func message(v any) string {
	m, ok := v.(map[string]any)
	if !ok {
		return cell(v)
	}
	var text string
	for _, k := range []string{"message", "error", "detail", "reason"} {
		if s, ok := m[k].(string); ok && s != "" {
			text = s
			break
		}
	}
	for _, k := range []string{"file", "name", "field", "resource"} {
		if s, ok := m[k].(string); ok && s != "" {
			if text == "" {
				break
			}
			return s + ": " + text
		}
	}
	if text != "" {
		return text
	}
	data, _ := json.Marshal(m)
	return string(data)
}

// truncate shortens a table cell to n runes; -o json or yaml shows it whole.
func truncate(s string, n int) string {
	s = strings.ReplaceAll(s, "\n", " ")
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return string(r[:n-1]) + "…"
}
