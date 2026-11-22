package cmd

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"
	"gopkg.in/yaml.v3"

	"github.com/10e-ab/alternera_proxy/cli/internal/archive"
	"github.com/10e-ab/alternera_proxy/cli/internal/client"
)

// Spec is an apply file: tenants, each with its members and resources. A
// file with no `tenants` describes one tenant at its top level, the one
// --tenant (or the context) names.
type Spec struct {
	TenantSpec `yaml:",inline"`
	Tenants    []TenantSpec `yaml:"tenants"`
}

// TenantSpec is one tenant. Environments carry their own variables;
// `variables` are the global ones. Sites and proxy users are written as
// the export writes them (`alternera export` shows the fields).
type TenantSpec struct {
	Name         string           `yaml:"name"`
	Slug         string           `yaml:"slug"`
	Members      []MemberSpec     `yaml:"members"`
	Environments []EnvSpec        `yaml:"environments"`
	Variables    []map[string]any `yaml:"variables"`
	ReverseSites []map[string]any `yaml:"reverse_sites"`
	ProxyUsers   []map[string]any `yaml:"proxy_users"`
	Imports      []ImportSpec     `yaml:"import"`
}

type MemberSpec struct {
	Email string `yaml:"email"`
	Role  string `yaml:"role"`
}

type EnvSpec struct {
	Name        string           `yaml:"name"`
	Description string           `yaml:"description"`
	Color       string           `yaml:"color"`
	Variables   []map[string]any `yaml:"variables"`
}

type ImportSpec struct {
	File    string `yaml:"file"`
	Mode    string `yaml:"mode"`
	Secrets string `yaml:"secrets"`
}

// plannedTenant is what phase one found for one tenant.
type plannedTenant struct {
	spec     TenantSpec
	id       string // empty: to be created
	contents archive.Contents
	secrets  map[string]string
	members  []MemberSpec // to add or change
}

func (a *app) applyCommand() *cobra.Command {
	var file string
	var dryRun bool
	c := &cobra.Command{
		Use:   "apply -f FILE",
		Short: "Bring tenants to what a YAML file describes",
		Long: `apply creates the tenants a file names when they are missing, sets their
members' roles, and writes their environments, variables, reverse sites and
proxy users, then imports the archives the file lists. It first shows the
plan, then asks.

A record is written in the fields the file states: a field it leaves out
keeps its value, so applying the same file twice changes nothing. Records
it does not name are left alone; members are added or changed, never
removed.

  tenants:
    - name: Acme
      members:
        - {email: ops@example.com, role: tenant_admin}
      environments:
        - name: staging
          variables:
            - {key: API_URL, value: https://staging.example.com}
            - {key: TOKEN, secret: true, from_env: STAGING_TOKEN}
      variables:
        - {key: REGION, value: eu}
      reverse_sites:
        - name: api
          hostnames: [api.example.com]
          upstream_scheme: http
          upstream_host: api-internal.example.com
          upstream_port: 8080
      import:
        - {file: pipelines.zip, mode: update_existing}

A secret takes its value from from_env, from_file or value; one with none
keeps the value the tenant stores, and is refused where it stores none. Relative paths are read from the
file's directory.`,
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			data, err := readInput(file)
			if err != nil {
				return err
			}
			var spec Spec
			dec := yaml.NewDecoder(strings.NewReader(string(data)))
			dec.KnownFields(true)
			if err := dec.Decode(&spec); err != nil {
				return usagef("reading %s: %v", file, err)
			}
			dir := "."
			if file != "-" {
				dir = filepath.Dir(file)
			}
			return a.apply(spec, dir, dryRun)
		},
	}
	c.Flags().StringVarP(&file, "file", "f", "", "the apply file (- for stdin)")
	c.Flags().BoolVar(&dryRun, "dry-run", false, "show the plan and stop")
	_ = c.MarkFlagRequired("file")
	return c
}

func (a *app) apply(spec Spec, dir string, dryRun bool) error {
	cl, err := a.client()
	if err != nil {
		return err
	}
	tenants := spec.Tenants
	if len(tenants) == 0 {
		if spec.Name != "" {
			return usagef("a file with no `tenants` describes the --tenant one: drop its name, or list it under tenants")
		}
		tenants = []TenantSpec{spec.TenantSpec}
	} else if !emptyTenant(spec.TenantSpec) {
		return usagef("put everything under `tenants`, or nothing: the file mixes both")
	}

	// Phase one: find what is there and say what would change.
	var plans []plannedTenant
	for _, t := range tenants {
		p, err := a.planTenant(cl, t, dir)
		if err != nil {
			return err
		}
		plans = append(plans, p)
	}

	changes := false
	for _, p := range plans {
		if a.showPlan(p) {
			changes = true
		}
	}
	if dryRun {
		return nil
	}
	if !changes {
		fmt.Fprintln(a.stderr, "nothing to change")
		return nil
	}
	ok, err := a.confirm("Apply this plan")
	if err != nil || !ok {
		return orAborted(err)
	}

	// Phase two: in the order things refer to each other.
	for _, p := range plans {
		if err := a.executeTenant(cl, p, dir); err != nil {
			return fmt.Errorf("tenant %s: %w", tenantTitle(p.spec), err)
		}
	}
	fmt.Fprintln(a.stderr, "applied")
	return nil
}

func emptyTenant(t TenantSpec) bool {
	return t.Name == "" && t.Slug == "" && len(t.Members) == 0 && len(t.Environments) == 0 &&
		len(t.Variables) == 0 && len(t.ReverseSites) == 0 && len(t.ProxyUsers) == 0 && len(t.Imports) == 0
}

func tenantTitle(t TenantSpec) string {
	if t.Name != "" {
		return t.Name
	}
	return "(current)"
}

func (a *app) planTenant(cl *client.Client, t TenantSpec, dir string) (plannedTenant, error) {
	p := plannedTenant{spec: t, secrets: map[string]string{}}

	switch {
	case t.Name == "":
		id, err := a.tenant()
		if err != nil {
			return p, err
		}
		p.id = id
	default:
		ref := t.Slug
		if ref == "" {
			ref = t.Name
		}
		id, err := findTenant(cl, ref)
		if err == nil {
			p.id = id
		} else if !strings.HasPrefix(err.Error(), "no tenant") {
			return p, err
		}
	}

	contents, secrets, keep, err := specContents(t)
	if err != nil {
		return p, err
	}
	p.contents, p.secrets = contents, secrets
	if err := a.checkKeptSecrets(p, keep); err != nil {
		return p, err
	}

	for _, imp := range t.Imports {
		if imp.File == "" {
			return p, usagef("tenant %s: an import needs a file", tenantTitle(t))
		}
		if _, err := os.Stat(resolve(dir, imp.File)); err != nil {
			return p, usagef("tenant %s: %v", tenantTitle(t), err)
		}
	}

	for _, m := range t.Members {
		if m.Email == "" || m.Role == "" {
			return p, usagef("tenant %s: a member needs an email and a role", tenantTitle(t))
		}
	}
	if p.id == "" {
		p.members = t.Members
		return p, nil
	}
	a.tenantID = p.id
	current, err := a.members()
	if err != nil {
		return p, err
	}
	roles := map[string]string{}
	for _, m := range current {
		roles[strings.ToLower(fmt.Sprint(m["email"]))] = fmt.Sprint(m["role"])
	}
	for _, m := range t.Members {
		if roles[strings.ToLower(m.Email)] != m.Role {
			p.members = append(p.members, m)
		}
	}
	return p, nil
}

// specContents turns a tenant's resources into the archive's documents.
// The labels it also returns are the secrets that name no value and so
// keep the stored one.
func specContents(t TenantSpec) (archive.Contents, map[string]string, []string, error) {
	var c archive.Contents
	secrets := map[string]string{}
	var keep []string

	addVar := func(env string, v map[string]any) error {
		key, _ := v["key"].(string)
		if key == "" {
			return usagef("tenant %s: a variable needs a key", tenantTitle(t))
		}
		for k := range v {
			switch k {
			case "key", "value", "secret", "description", "from_env", "from_file":
			default:
				return usagef("variable %s: unknown field %q", variableLabel(env, key), k)
			}
		}
		secret := v["secret"] == true
		value, has, err := secretValue(v)
		if err != nil {
			return err
		}
		if !secret && !has {
			return usagef("variable %s: needs a value", variableLabel(env, key))
		}
		description, _ := v["description"].(string)
		doc, s := variableDoc(env, key, value, description, secret)
		if secret && !has {
			delete(s, variableLabel(env, key))
			keep = append(keep, variableLabel(env, key))
		}
		for k, val := range s {
			secrets[k] = val
		}
		c.Variables = append(c.Variables, doc)
		return nil
	}

	for _, e := range t.Environments {
		if e.Name == "" {
			return c, nil, nil, usagef("tenant %s: an environment needs a name", tenantTitle(t))
		}
		doc := map[string]any{"name": e.Name}
		if e.Description != "" {
			doc["description"] = e.Description
		}
		if e.Color != "" {
			doc["color"] = e.Color
		}
		c.Environments = append(c.Environments, doc)
		for _, v := range e.Variables {
			if err := addVar(e.Name, v); err != nil {
				return c, nil, nil, err
			}
		}
	}
	for _, v := range t.Variables {
		if err := addVar("", v); err != nil {
			return c, nil, nil, err
		}
	}
	c.ReverseSites = t.ReverseSites
	c.ProxyUsers = t.ProxyUsers
	return c, secrets, keep, nil
}

func resolve(dir, file string) string {
	if filepath.IsAbs(file) {
		return file
	}
	return filepath.Join(dir, file)
}

// checkKeptSecrets refuses a secret that names no value where the tenant
// stores none to keep: applied, it would be left out and the rest written.
func (a *app) checkKeptSecrets(p plannedTenant, keep []string) error {
	if len(keep) == 0 {
		return nil
	}
	if p.id == "" {
		return usagef("tenant %s: secret %s needs a value (from_env, from_file or value): the tenant is new",
			tenantTitle(p.spec), keep[0])
	}
	pv, err := a.previewContents(p)
	if err != nil {
		return err
	}
	for _, s := range pv.Secrets {
		if !s.Stored && !s.Supplied {
			return usagef("tenant %s: secret %s needs a value (from_env, from_file or value): the tenant stores none",
				tenantTitle(p.spec), s.Name)
		}
	}
	return nil
}

// showPlan prints one tenant's plan and reports whether it changes anything.
func (a *app) showPlan(p plannedTenant) bool {
	changes := false
	title := tenantTitle(p.spec)
	if p.id == "" {
		fmt.Fprintf(a.stdout, "tenant %s: create\n", title)
		changes = true
	} else {
		fmt.Fprintf(a.stdout, "tenant %s:\n", title)
	}
	for _, m := range p.members {
		fmt.Fprintf(a.stdout, "  member   %s → %s\n", m.Email, m.Role)
		changes = true
	}

	if !p.contents.Empty() {
		if p.id == "" {
			// Nothing to compare with: every record is new.
			for _, d := range p.contents.Environments {
				fmt.Fprintf(a.stdout, "  create   environment %v\n", d["name"])
			}
			for _, d := range p.contents.Variables {
				fmt.Fprintf(a.stdout, "  create   variable %s\n", variableLabel(str(d["environment"]), str(d["key"])))
			}
			for _, d := range p.contents.ReverseSites {
				fmt.Fprintf(a.stdout, "  create   reverse_site %v\n", d["name"])
			}
			for _, d := range p.contents.ProxyUsers {
				fmt.Fprintf(a.stdout, "  create   proxy_user %v\n", d["display_name"])
			}
			changes = true
		} else {
			pv, err := a.previewContents(p)
			if err != nil {
				fmt.Fprintln(a.stderr, "error:", err)
				return true
			}
			for _, c := range pv.Changes {
				action := cell(c["action"])
				if action == "update" || action == "create" {
					fmt.Fprintf(a.stdout, "  %-8s %s %s\n", action, cell(c["resource_type"]), cell(c["name"]))
					changes = true
				}
			}
			for _, w := range pv.Warnings {
				fmt.Fprintln(a.stderr, "  warning:", message(w))
			}
			for _, e := range pv.Errors {
				fmt.Fprintln(a.stderr, "  error:", message(e))
				changes = true
			}
		}
	}
	for _, imp := range p.spec.Imports {
		fmt.Fprintf(a.stdout, "  import   %s (%s)\n", imp.File, modeOr(imp.Mode))
		changes = true
	}
	return changes
}

func modeOr(mode string) string {
	if mode == "" {
		return "update_existing"
	}
	return mode
}

func (a *app) previewContents(p plannedTenant) (preview, error) {
	a.tenantID = p.id
	arch, err := archive.Build(p.contents, "alternera cli apply")
	if err != nil {
		return preview{}, err
	}
	base := "/tenants/" + p.id
	return a.validate(a.cli, base, arch, importOptions{
		mode: "update_existing", secrets: p.secrets, filename: "apply.zip",
		include: resourceGroups(),
	})
}

// resourceGroups includes the four groups apply writes.
func resourceGroups() map[string]bool {
	include := onlyGroup("environments")
	for _, g := range []string{"variables", "reverse_sites", "proxy_users"} {
		include[g] = true
	}
	return include
}

func (a *app) executeTenant(cl *client.Client, p plannedTenant, dir string) error {
	if p.id == "" {
		body := map[string]any{"name": p.spec.Name}
		if p.spec.Slug != "" {
			body["slug"] = p.spec.Slug
		}
		var out struct {
			Data struct {
				ID string `json:"id"`
			} `json:"data"`
		}
		if err := cl.JSON("POST", "/api/admin/tenants", body, &out); err != nil {
			return err
		}
		p.id = out.Data.ID
		fmt.Fprintf(a.stderr, "created tenant %s\n", p.spec.Name)
	}
	a.tenantID = p.id

	for _, m := range p.members {
		path := "/api/tenants/" + p.id + "/members/" + urlEscape(m.Email)
		if err := cl.JSON("PUT", path, map[string]any{"role": m.Role}, nil); err != nil {
			return fmt.Errorf("member %s: %w", m.Email, err)
		}
	}

	if !p.contents.Empty() {
		arch, err := archive.Build(p.contents, "alternera cli apply")
		if err != nil {
			return err
		}
		if err := a.runImport(arch, importOptions{
			mode: "update_existing", secrets: p.secrets, quiet: true,
			filename: "apply.zip", include: resourceGroups(),
		}); err != nil {
			return err
		}
	}

	for _, imp := range p.spec.Imports {
		data, err := os.ReadFile(resolve(dir, imp.File))
		if err != nil {
			return usagef("reading %s: %v", imp.File, err)
		}
		secrets := map[string]string{}
		if imp.Secrets != "" {
			if secrets, err = readSecrets(resolve(dir, imp.Secrets)); err != nil {
				return err
			}
		}
		if err := a.runImport(data, importOptions{
			mode: modeOr(imp.Mode), secrets: secrets, quiet: true,
			filename: filepath.Base(imp.File),
		}); err != nil {
			return fmt.Errorf("import %s: %w", imp.File, err)
		}
	}
	return nil
}

func str(v any) string {
	if v == nil {
		return ""
	}
	return fmt.Sprint(v)
}
