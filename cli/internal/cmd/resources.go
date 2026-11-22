package cmd

import (
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/spf13/cobra"
	"gopkg.in/yaml.v3"

	"github.com/10e-ab/alternera_proxy/cli/internal/client"
)

// resource is a tenant's JSON:API collection the generic verbs work on:
// list, get, create -f, update NAME -f, delete.
type resource struct {
	use     string
	aliases []string
	short   string
	path    string // under /tenants/:tenant_id
	typ     string
	key     string // the attribute a record is named by
	columns []string
	create  bool
	update  bool
	// toggles are PATCH /:id/<name> routes with no body (a site's enable).
	toggles []string
	// tenantInAttrs: create needs tenant_id among the attributes.
	tenantInAttrs bool
}

var resources = []resource{
	{
		use: "sites", aliases: []string{"site", "reverse-sites"}, short: "Reverse sites",
		path: "/reverse-sites", typ: "reverse_site", key: "name",
		columns: []string{"name", "hostnames", "enabled", "upstream_scheme", "upstream_host", "upstream_port"},
		create:  true, update: true, toggles: []string{"enable", "disable"},
	},
	{
		use: "envs", aliases: []string{"env", "environments"}, short: "Environments",
		path: "/environments", typ: "environment", key: "name",
		columns: []string{"name", "is_active", "color", "description"},
		create:  true, update: true,
	},
	{
		use: "proxy-users", aliases: []string{"proxy-user"}, short: "Proxy users",
		path: "/proxy-users", typ: "proxy_user", key: "display_name",
		columns: []string{"display_name", "username", "active", "auth_methods"},
		create:  true, update: true, tenantInAttrs: true,
	},
	{
		use: "apis", aliases: []string{"api", "api-definitions"}, short: "API definitions (import them with `alternera import`)",
		path: "/api-definitions", typ: "api_definition", key: "name",
		columns: []string{"name", "namespace", "base_path", "revision"},
	},
	{
		use: "pipelines", aliases: []string{"pipeline"}, short: "Pipelines",
		path: "/pipelines", typ: "pipeline", key: "name",
		columns: []string{"name", "enabled", "description"},
		create:  true, update: true, tenantInAttrs: true,
	},
	{
		use: "tests", aliases: []string{"test"}, short: "Tests",
		path: "/tests", typ: "test", key: "name",
		columns: []string{"name", "type", "enabled", "host_pattern"},
		create:  true, update: true, tenantInAttrs: true,
	},
}

func (a *app) resourceCommand(r resource) *cobra.Command {
	c := &cobra.Command{Use: r.use, Aliases: r.aliases, Short: r.short}

	c.AddCommand(&cobra.Command{
		Use: "list", Aliases: []string{"ls"}, Short: "List them",
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			base, cl, err := a.tenantPath(r.path)
			if err != nil {
				return err
			}
			rows, err := cl.List(base, nil)
			if err != nil {
				return err
			}
			return a.print(flatten(rows), r.columns)
		},
	})

	c.AddCommand(&cobra.Command{
		Use: "get NAME", Short: "Show one, by name or id",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			base, cl, err := a.tenantPath(r.path)
			if err != nil {
				return err
			}
			rec, err := findRecord(cl, base, r.key, args[0])
			if err != nil {
				return err
			}
			return a.printOne(flat(rec))
		},
	})

	if r.create {
		var file string
		create := &cobra.Command{
			Use: "create -f FILE", Short: "Create one from a YAML or JSON file of attributes",
			Args: cobra.NoArgs,
			RunE: func(*cobra.Command, []string) error {
				attrs, err := readAttrs(file)
				if err != nil {
					return err
				}
				base, cl, err := a.tenantPath(r.path)
				if err != nil {
					return err
				}
				if r.tenantInAttrs {
					attrs["tenant_id"] = a.tenantID
				}
				rec, meta, err := cl.Create(base, r.typ, attrs)
				if err != nil {
					return err
				}
				fmt.Fprintf(a.stderr, "created %s %s\n", r.typ, nameOf(rec, r.key))
				out := flat(rec)
				for k, v := range meta {
					// A proxy user's generated password, shown this once.
					out[k] = v
				}
				return a.printOne(out)
			},
		}
		create.Flags().StringVarP(&file, "file", "f", "", "attributes file (- for stdin)")
		_ = create.MarkFlagRequired("file")
		c.AddCommand(create)
	}

	if r.update {
		var file string
		update := &cobra.Command{
			Use: "update NAME -f FILE", Short: "Change the attributes a file states",
			Args: cobra.ExactArgs(1),
			RunE: func(_ *cobra.Command, args []string) error {
				attrs, err := readAttrs(file)
				if err != nil {
					return err
				}
				base, cl, err := a.tenantPath(r.path)
				if err != nil {
					return err
				}
				rec, err := findRecord(cl, base, r.key, args[0])
				if err != nil {
					return err
				}
				updated, _, err := cl.Update(base+"/"+rec.ID, r.typ, rec.ID, attrs)
				if err != nil {
					return err
				}
				fmt.Fprintf(a.stderr, "updated %s %s\n", r.typ, nameOf(updated, r.key))
				return nil
			},
		}
		update.Flags().StringVarP(&file, "file", "f", "", "attributes file (- for stdin)")
		_ = update.MarkFlagRequired("file")
		c.AddCommand(update)
	}

	for _, toggle := range r.toggles {
		toggle := toggle
		c.AddCommand(&cobra.Command{
			Use: toggle + " NAME", Short: strings.ToUpper(toggle[:1]) + toggle[1:] + " one",
			Args: cobra.ExactArgs(1),
			RunE: func(_ *cobra.Command, args []string) error {
				base, cl, err := a.tenantPath(r.path)
				if err != nil {
					return err
				}
				rec, err := findRecord(cl, base, r.key, args[0])
				if err != nil {
					return err
				}
				if _, _, err := cl.Update(base+"/"+rec.ID+"/"+toggle, r.typ, rec.ID, nil); err != nil {
					return err
				}
				fmt.Fprintf(a.stderr, "%sd %s %s\n", strings.TrimSuffix(toggle, "e"), r.typ, nameOf(rec, r.key))
				return nil
			},
		})
	}

	c.AddCommand(&cobra.Command{
		Use: "delete NAME", Aliases: []string{"rm"}, Short: "Delete one",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			base, cl, err := a.tenantPath(r.path)
			if err != nil {
				return err
			}
			rec, err := findRecord(cl, base, r.key, args[0])
			if err != nil {
				return err
			}
			ok, err := a.confirm(fmt.Sprintf("Delete %s %q", r.typ, nameOf(rec, r.key)))
			if err != nil || !ok {
				return orAborted(err)
			}
			if err := cl.Delete(base + "/" + rec.ID); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "deleted %s %s\n", r.typ, nameOf(rec, r.key))
			return nil
		},
	})
	return c
}

// tenantPath is /tenants/<id><path> for the resolved tenant.
func (a *app) tenantPath(path string) (string, *client.Client, error) {
	id, err := a.tenant()
	if err != nil {
		return "", nil, err
	}
	return "/tenants/" + id + path, a.cli, nil
}

func orAborted(err error) error {
	if err != nil {
		return err
	}
	return usagef("aborted")
}

// findRecord finds a record by id, else by its key attribute.
func findRecord(c *client.Client, base, key, ref string) (client.Resource, error) {
	if uuidRE.MatchString(ref) {
		return c.Get(base + "/" + strings.ToLower(ref))
	}
	rows, err := c.List(base, nil)
	if err != nil {
		return client.Resource{}, err
	}
	var found []client.Resource
	for _, r := range rows {
		if fmt.Sprint(r.Attributes[key]) == ref {
			found = append(found, r)
		}
	}
	switch len(found) {
	case 1:
		return found[0], nil
	case 0:
		return client.Resource{}, fmt.Errorf("nothing named %q", ref)
	default:
		return client.Resource{}, fmt.Errorf("%d records are named %q; give the id", len(found), ref)
	}
}

func nameOf(r client.Resource, key string) string {
	if v, ok := r.Attributes[key]; ok && v != nil {
		return fmt.Sprint(v)
	}
	return r.ID
}

func flat(r client.Resource) map[string]any {
	out := map[string]any{"id": r.ID}
	for k, v := range r.Attributes {
		out[k] = v
	}
	return out
}

func flatten(rows []client.Resource) []map[string]any {
	out := make([]map[string]any, len(rows))
	for i, r := range rows {
		out[i] = flat(r)
	}
	return out
}

// readAttrs reads a YAML (or JSON, which is YAML) map of attributes.
func readAttrs(file string) (map[string]any, error) {
	data, err := readInput(file)
	if err != nil {
		return nil, err
	}
	var attrs map[string]any
	if err := yaml.Unmarshal(data, &attrs); err != nil {
		return nil, usagef("reading %s: %v", file, err)
	}
	if attrs == nil {
		return nil, usagef("%s holds no attributes", file)
	}
	return attrs, nil
}

func readInput(file string) ([]byte, error) {
	if file == "-" {
		return io.ReadAll(os.Stdin)
	}
	data, err := os.ReadFile(file)
	if err != nil {
		return nil, usagef("reading %s: %v", file, err)
	}
	return data, nil
}
