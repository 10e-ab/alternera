package cmd

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/spf13/cobra"

	"github.com/10e-ab/alternera_proxy/cli/internal/client"
)

func (a *app) exportCommand() *cobra.Command {
	var outFile string
	c := &cobra.Command{
		Use:   "export",
		Short: "Write the tenant's configuration to a ZIP archive",
		Long: `export writes everything the tenant's configuration holds to one archive:
tests, pipelines, recipes, schemas, API definitions, settings, environments,
variables, reverse sites and proxy users. Secret variables travel without
their values, proxy users without their credentials.`,
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			base, cl, err := a.tenantPath("")
			if err != nil {
				return err
			}
			data, err := cl.Do("GET", "/api"+base+"/export", nil, "", "*/*") // the :tenant_api pipeline negotiates JSON only
			if err != nil {
				return err
			}
			if outFile == "" {
				outFile = fmt.Sprintf("alternera-export-%s.zip", time.Now().Format("20060102-150405"))
			}
			if outFile == "-" {
				_, err = a.stdout.Write(data)
				return err
			}
			if err := os.WriteFile(outFile, data, 0o600); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "wrote %s (%d bytes)\n", outFile, len(data))
			return nil
		},
	}
	c.Flags().StringVarP(&outFile, "out", "O", "", "file to write (- for stdout; default: alternera-export-<time>.zip)")
	return c
}

// importOptions is how an archive is imported.
type importOptions struct {
	mode     string
	dryRun   bool
	secrets  map[string]string
	include  map[string]bool // include_<group> → false leaves the group out
	filename string
	// ask fills in missing secrets on a terminal.
	ask bool
	// quiet applies without showing the preview or asking: the caller
	// showed and confirmed its own plan.
	quiet bool
}

var importGroups = []string{
	"tests", "pipelines", "settings", "recipes", "schemas", "api_definitions",
	"environments", "variables", "reverse_sites", "proxy_users",
}

func (a *app) importCommand() *cobra.Command {
	var mode, secretsFile string
	var dryRun bool
	var only, skip []string
	c := &cobra.Command{
		Use:   "import FILE",
		Short: "Import an export archive into the tenant",
		Long: `import shows what the archive would change (the install's own preview),
asks, and applies it. Records are matched by name.

Modes: create_only (default) skips what the tenant has; update_existing
writes what the file states into matching records; overwrite_all replaces
them.

Secret variables need their values: --secrets FILE of KEY=value lines (a
variable of an environment as env/KEY=value). On a terminal, the CLI asks
for any that are still missing.`,
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			data, err := os.ReadFile(args[0])
			if err != nil {
				return usagef("reading %s: %v", args[0], err)
			}
			secrets := map[string]string{}
			if secretsFile != "" {
				if secrets, err = readSecrets(secretsFile); err != nil {
					return err
				}
			}
			include, err := includeFlags(only, skip)
			if err != nil {
				return err
			}
			return a.runImport(data, importOptions{
				mode: mode, dryRun: dryRun, secrets: secrets, include: include,
				filename: filepath.Base(args[0]), ask: true,
			})
		},
	}
	c.Flags().StringVar(&mode, "mode", "create_only", "create_only, update_existing or overwrite_all")
	c.Flags().StringVar(&secretsFile, "secrets", "", "file of KEY=value lines for the secret variables")
	c.Flags().BoolVar(&dryRun, "dry-run", false, "show the preview and stop")
	c.Flags().StringSliceVar(&only, "only", nil, "import only these groups ("+strings.Join(importGroups, ", ")+")")
	c.Flags().StringSliceVar(&skip, "skip", nil, "leave these groups out")
	return c
}

func includeFlags(only, skip []string) (map[string]bool, error) {
	known := map[string]bool{}
	for _, g := range importGroups {
		known[g] = true
	}
	include := map[string]bool{}
	for _, g := range append(append([]string{}, only...), skip...) {
		if !known[g] {
			return nil, usagef("unknown group %q: use %s", g, strings.Join(importGroups, ", "))
		}
	}
	if len(only) > 0 {
		for _, g := range importGroups {
			include[g] = false
		}
		for _, g := range only {
			include[g] = true
		}
	}
	for _, g := range skip {
		include[g] = false
	}
	return include, nil
}

// readSecrets reads KEY=value lines; # starts a comment.
func readSecrets(file string) (map[string]string, error) {
	f, err := os.Open(file)
	if err != nil {
		return nil, usagef("reading %s: %v", file, err)
	}
	defer f.Close()
	out := map[string]string{}
	sc := bufio.NewScanner(f)
	for n := 1; sc.Scan(); n++ {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok || strings.TrimSpace(k) == "" {
			return nil, usagef("%s:%d: expected KEY=value", file, n)
		}
		out[strings.TrimSpace(k)] = v
	}
	return out, sc.Err()
}

type preview struct {
	Valid    bool                      `json:"valid"`
	Errors   []any                     `json:"errors"`
	Warnings []any                     `json:"warnings"`
	Summary  map[string]map[string]any `json:"summary"`
	Changes  []map[string]any          `json:"changes"`
	Secrets  []struct {
		Name     string `json:"name"`
		Stored   bool   `json:"stored"`
		Supplied bool   `json:"supplied"`
	} `json:"secrets"`
	Variables []map[string]any `json:"variables"`
}

// runImport validates the archive, shows the preview, asks and applies.
func (a *app) runImport(data []byte, o importOptions) error {
	base, cl, err := a.tenantPath("")
	if err != nil {
		return err
	}
	if o.filename == "" {
		o.filename = "alternera.zip"
	}
	if o.secrets == nil {
		o.secrets = map[string]string{}
	}

	p, err := a.validate(cl, base, data, o)
	if err != nil {
		return err
	}

	// Ask for the secrets still missing, then preview again with them.
	if o.ask && a.interactive() {
		asked := false
		for _, s := range p.Secrets {
			if !s.Supplied && !s.Stored {
				v, err := a.promptSecret("Value of secret " + s.Name)
				if err != nil {
					return err
				}
				o.secrets[s.Name] = v
				asked = true
			}
		}
		if asked {
			if p, err = a.validate(cl, base, data, o); err != nil {
				return err
			}
		}
	}

	switch {
	case o.quiet && p.Valid:
	case a.output == "json" || a.output == "yaml":
		if err := a.printOne(p); err != nil {
			return err
		}
	default:
		a.showPreview(p)
	}
	if !p.Valid {
		return fmt.Errorf("the install refused the archive")
	}
	if o.dryRun {
		return nil
	}
	if noChanges(p) {
		if !o.quiet {
			fmt.Fprintln(a.stderr, "nothing to change")
		}
		return nil
	}
	if !o.quiet {
		ok, err := a.confirm("Apply these changes")
		if err != nil || !ok {
			return orAborted(err)
		}
	}

	var applied struct {
		Data struct {
			Results map[string]any `json:"results"`
		} `json:"data"`
		Errors []any `json:"errors"`
	}
	err = cl.Upload("/api"+base+"/import/apply", o.filename, data, a.importFields(o), &applied)
	if err != nil {
		for _, e := range applied.Errors {
			fmt.Fprintln(a.stderr, "  -", message(e))
		}
		return err
	}
	if o.quiet {
		return resultErrors(applied.Data.Results, a)
	}
	return a.showResults(applied.Data.Results)
}

// resultErrors reports only what failed.
func resultErrors(results map[string]any, a *app) error {
	failed := 0
	for g, v := range results {
		m, ok := v.(map[string]any)
		if !ok {
			continue
		}
		if errs, ok := m["errors"].([]any); ok {
			for _, e := range errs {
				fmt.Fprintf(a.stderr, "error: %s: %s\n", g, message(e))
			}
		}
		if n, ok := m["failed"].(float64); ok {
			failed += int(n)
		}
	}
	if failed > 0 {
		return fmt.Errorf("%d records failed", failed)
	}
	return nil
}

func (a *app) validate(cl *client.Client, base string, data []byte, o importOptions) (preview, error) {
	var out struct {
		Data   preview `json:"data"`
		Errors []any   `json:"errors"`
	}
	err := cl.Upload("/api"+base+"/import/validate", o.filename, data, a.importFields(o), &out)
	var apiErr *client.APIError
	if err != nil {
		// A 422 still answers with the preview, which says why.
		if asAPI(err, &apiErr) && apiErr.Status == 422 && out.Data.Summary != nil {
			return out.Data, nil
		}
		for _, e := range out.Errors {
			fmt.Fprintln(a.stderr, "  -", message(e))
		}
		return out.Data, err
	}
	return out.Data, nil
}

func (a *app) importFields(o importOptions) map[string]string {
	fields := map[string]string{"import_mode": o.mode}
	for g, on := range o.include {
		fields["include_"+g] = fmt.Sprint(on)
	}
	if len(o.secrets) > 0 {
		js, _ := json.Marshal(o.secrets)
		fields["secrets"] = string(js)
	}
	return fields
}

func noChanges(p preview) bool {
	for _, s := range p.Summary {
		for k, v := range s {
			if k == "skip" || k == "unchanged" {
				continue
			}
			if n, ok := v.(float64); ok && n > 0 {
				return false
			}
		}
	}
	return true
}

func (a *app) showPreview(p preview) {
	groups := make([]string, 0, len(p.Summary))
	for g := range p.Summary {
		groups = append(groups, g)
	}
	sort.Strings(groups)
	rows := []map[string]any{}
	for _, g := range groups {
		row := map[string]any{"group": g}
		for k, v := range p.Summary[g] {
			row[k] = v
		}
		if !allZero(row) {
			rows = append(rows, row)
		}
	}
	if len(rows) == 0 {
		fmt.Fprintln(a.stdout, "The archive changes nothing.")
	} else {
		_ = a.print(rows, []string{"group", "create", "update", "skip"})
	}
	for _, c := range p.Changes {
		action := cell(c["action"])
		if action == "skip" || action == "unchanged" || action == "-" {
			continue
		}
		name := c["name"]
		if name == nil {
			name = c["key"]
		}
		fmt.Fprintf(a.stdout, "  %-8s %s %s\n", action, cell(c["resource_type"]), cell(name))
	}
	for _, s := range p.Secrets {
		state := "missing"
		switch {
		case s.Supplied:
			state = "supplied"
		case s.Stored:
			state = "keeps the stored value"
		}
		fmt.Fprintf(a.stdout, "  secret   %s: %s\n", s.Name, state)
	}
	for _, w := range p.Warnings {
		fmt.Fprintln(a.stderr, "warning:", message(w))
	}
	for _, e := range p.Errors {
		fmt.Fprintln(a.stderr, "error:", message(e))
	}
}

func allZero(row map[string]any) bool {
	for k, v := range row {
		if k == "group" {
			continue
		}
		if n, ok := v.(float64); ok && n != 0 {
			return false
		}
	}
	return true
}

func (a *app) showResults(results map[string]any) error {
	if a.output == "json" || a.output == "yaml" {
		return a.printOne(results)
	}
	groups := make([]string, 0, len(results))
	for g := range results {
		groups = append(groups, g)
	}
	sort.Strings(groups)
	rows := []map[string]any{}
	failed := 0
	for _, g := range groups {
		m, ok := results[g].(map[string]any)
		if !ok {
			continue
		}
		row := map[string]any{"group": g}
		for _, k := range []string{"created", "updated", "unchanged", "skipped", "failed"} {
			if v, ok := m[k]; ok {
				row[k] = v
			}
		}
		if n, ok := m["failed"].(float64); ok {
			failed += int(n)
		}
		if !allZero(row) {
			rows = append(rows, row)
		}
		if errs, ok := m["errors"].([]any); ok {
			for _, e := range errs {
				fmt.Fprintf(a.stderr, "error: %s: %s\n", g, message(e))
			}
		}
	}
	if err := a.print(rows, []string{"group", "created", "updated", "unchanged", "skipped", "failed"}); err != nil {
		return err
	}
	if left, ok := results["variables_left"].([]any); ok && len(left) > 0 {
		fmt.Fprintf(a.stderr, "warning: the pipelines still need %d variables: %s\n", len(left), cell(left))
	}
	if failed > 0 {
		return fmt.Errorf("%d records failed", failed)
	}
	return nil
}
