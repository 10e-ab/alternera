package cmd

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/pem"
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
	// prepare fills in, before a create, what the install wants spelled out
	// (a CA certificate's subject, dates and fingerprint, read from its PEM).
	prepare func(attrs map[string]any) error
	// fixedOnSave: attributes the install keeps from create on (a
	// certificate and the fields read from it), which save leaves out of
	// an update.
	fixedOnSave []string
	// refs are attributes a file may give by name instead of id
	// (server_certificate: Shop for server_certificate_id).
	refs []nameRef
}

// noun is the record's type as messages say it: "server certificate"
// for the JSON:API type server_certificate, "CA" in capitals.
func (r resource) noun() string {
	words := strings.Split(r.typ, "_")
	for i, w := range words {
		if w == "ca" {
			words[i] = "CA"
		}
	}
	return strings.Join(words, " ")
}

// nameRef is an attribute a file names another record by: field holds its
// name, which is looked up under path by key and written as field_id.
type nameRef struct{ field, path, key string }

var resources = []resource{
	{
		use: "sites", aliases: []string{"site", "reverse-sites"}, short: "Reverse sites",
		path: "/reverse-sites", typ: "reverse_site", key: "name",
		columns: []string{"name", "hostnames", "enabled", "upstream_scheme", "upstream_host", "upstream_port"},
		create:  true, update: true, toggles: []string{"enable", "disable"},
		refs: []nameRef{{"server_certificate", "/server-certificates", "name"}},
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
		use: "server-certs", aliases: []string{"server-cert", "server-certificates"},
		short: "Server certificates reverse sites present (create with --file-value cert_pem=… key_pem=…)",
		path:  "/server-certificates", typ: "server_certificate", key: "name",
		columns: []string{"name", "subjects", "source", "not_after"},
		create:  true, update: true,
		fixedOnSave: certificateFields,
	},
	{
		use: "client-certs", aliases: []string{"client-cert", "upstream-client-certificates"},
		short: "Client certificates the proxy presents to upstreams (mutual TLS)",
		path:  "/upstream-client-certificates", typ: "upstream_client_certificate", key: "name",
		columns: []string{"name", "host_patterns", "active", "valid_until"},
		create:  true, update: true, toggles: []string{"activate", "deactivate"},
		fixedOnSave: certificateFields,
	},
	{
		use: "ca-certs", aliases: []string{"ca-cert", "upstream-ca-certificates"},
		short: "CA certificates the proxy trusts upstreams by (create with --file-value cert_pem=FILE)",
		path:  "/upstream-ca-certificates", typ: "upstream_ca_certificate", key: "name",
		columns: []string{"name", "subject", "pinned_host", "valid_until"},
		create:  true, update: true, tenantInAttrs: true, prepare: caMetadata,
		fixedOnSave: certificateFields,
	},
	{
		use: "proxy-client-certs", aliases: []string{"proxy-client-cert", "proxy-client-certificates"},
		short: "Client certificates callers sign in to the proxy with",
		path:  "/proxy-client-certificates", typ: "proxy_client_certificate", key: "name",
		columns: []string{"name", "proxy_user_id", "active", "valid_until"},
		create:  true, update: true, toggles: []string{"activate", "deactivate"},
		fixedOnSave: certificateFields,
		refs:        []nameRef{{"proxy_user", "/proxy-users", "display_name"}},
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

	create := func(attrs map[string]any) error {
		base, cl, err := a.tenantPath(r.path)
		if err != nil {
			return err
		}
		if r.tenantInAttrs {
			attrs["tenant_id"] = a.tenantID
		}
		if err := a.resolveRefs(r.refs, attrs); err != nil {
			return err
		}
		if r.prepare != nil {
			if err := r.prepare(attrs); err != nil {
				return err
			}
		}
		rec, meta, err := cl.Create(base, r.typ, attrs)
		if err != nil {
			return err
		}
		fmt.Fprintf(a.stderr, "created %s %s\n", r.noun(), nameOf(rec, r.key))
		out := flat(rec)
		for k, v := range meta {
			// A proxy user's generated password, shown this once.
			out[k] = v
		}
		return a.printOne(out)
	}
	// update changes rec, found under base by the caller.
	update := func(cl *client.Client, base string, rec client.Resource, attrs map[string]any) error {
		if err := a.resolveRefs(r.refs, attrs); err != nil {
			return err
		}
		updated, _, err := cl.Update(base+"/"+rec.ID, r.typ, rec.ID, attrs)
		if err != nil {
			return err
		}
		fmt.Fprintf(a.stderr, "updated %s %s\n", r.noun(), nameOf(updated, r.key))
		return nil
	}

	if r.create {
		var in attrInput
		cmd := &cobra.Command{
			Use: "create -f FILE", Short: "Create one from a YAML or JSON file of attributes",
			Args: cobra.NoArgs,
			RunE: func(*cobra.Command, []string) error {
				attrs, err := in.read()
				if err != nil {
					return err
				}
				return create(attrs)
			},
		}
		in.flags(cmd)
		c.AddCommand(cmd)
	}

	if r.update {
		var in attrInput
		cmd := &cobra.Command{
			Use: "update NAME -f FILE", Short: "Change the attributes a file states",
			Args: cobra.ExactArgs(1),
			RunE: func(_ *cobra.Command, args []string) error {
				attrs, err := in.read()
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
				return update(cl, base, rec, attrs)
			},
		}
		in.flags(cmd)
		c.AddCommand(cmd)
	}

	if r.create && r.update {
		var in attrInput
		cmd := &cobra.Command{
			Use:   "save -f FILE",
			Short: "Create one, or change the one the file names: safe to run again",
			Long: `save creates the record the file describes, or, when one with its name
exists, changes it to what the file states (an attribute the install keeps
fixed after create, such as a certificate, is then left out).`,
			Args: cobra.NoArgs,
			RunE: func(*cobra.Command, []string) error {
				attrs, err := in.read()
				if err != nil {
					return err
				}
				name, ok := attrs[r.key]
				if !ok {
					return usagef("the file names no %s", r.key)
				}
				base, cl, err := a.tenantPath(r.path)
				if err != nil {
					return err
				}
				rec, err := findRecord(cl, base, r.key, fmt.Sprint(name))
				if err != nil {
					if strings.HasPrefix(err.Error(), "nothing named") {
						return create(attrs)
					}
					return err
				}
				delete(attrs, "tenant_id")
				if len(r.fixedOnSave) > 0 {
					a.warnIfCertificateDiffers(r, rec, attrs)
				}
				for _, fixed := range r.fixedOnSave {
					delete(attrs, fixed)
				}
				return update(cl, base, rec, attrs)
			},
		}
		in.flags(cmd)
		c.AddCommand(cmd)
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
				fmt.Fprintf(a.stderr, "%sd %s %s\n", strings.TrimSuffix(toggle, "e"), r.noun(), nameOf(rec, r.key))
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
			ok, err := a.confirm(fmt.Sprintf("Delete %s %q", r.noun(), nameOf(rec, r.key)))
			if err != nil || !ok {
				return orAborted(err)
			}
			if err := cl.Delete(base + "/" + rec.ID); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "deleted %s %s\n", r.noun(), nameOf(rec, r.key))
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

// certificateFields are what a save leaves out of a certificate that
// exists: the install keeps a certificate, its key and what it read from
// them from create on (replace one by deleting it).
var certificateFields = []string{"cert_pem", "key_pem", "chain_pem",
	"subject", "issuer", "valid_from", "valid_until", "fingerprint_sha256", "serial_number", "key_type", "key_size"}

// warnIfCertificateDiffers says when the file's certificate is not the one
// the install keeps, which a save cannot change: without it, a reissued
// certificate saved again looks updated while the old one stays in use.
func (a *app) warnIfCertificateDiffers(r resource, rec client.Resource, attrs map[string]any) {
	text, ok := attrs["cert_pem"].(string)
	if !ok {
		return
	}
	block, _ := pem.Decode([]byte(text))
	if block == nil {
		return
	}
	sum := sha256.Sum256(block.Bytes)
	file := hex.EncodeToString(sum[:])
	kept := strings.ToLower(strings.ReplaceAll(fmt.Sprint(rec.Attributes["fingerprint_sha256"]), ":", ""))
	if kept != file {
		fmt.Fprintf(a.stderr, "warning: %s %s keeps the certificate it was made with, not the file's (sha256 %s): delete it and save again to replace it\n",
			r.noun(), nameOf(rec, r.key), file)
	}
}

// resolveRefs replaces each attribute that names a record by the record's
// id: a site's server_certificate: Shop becomes server_certificate_id.
func (a *app) resolveRefs(refs []nameRef, attrs map[string]any) error {
	for _, ref := range refs {
		name, ok := attrs[ref.field].(string)
		if !ok {
			continue
		}
		base, cl, err := a.tenantPath(ref.path)
		if err != nil {
			return err
		}
		rec, err := findRecord(cl, base, ref.key, name)
		if err != nil {
			return fmt.Errorf("%s %q: %w", strings.ReplaceAll(ref.field, "_", " "), name, err)
		}
		delete(attrs, ref.field)
		attrs[ref.field+"_id"] = rec.ID
	}
	return nil
}

// attrInput is a write's attributes: a file (-f), then files read whole
// into attributes (--file-value cert_pem=server.crt) and environment
// variables (--env-value client_secret=CARRIER_SECRET), which win over it.
type attrInput struct {
	file   string
	values []string
	envs   []string
}

func (in *attrInput) flags(c *cobra.Command) {
	c.Flags().StringVarP(&in.file, "file", "f", "", "attributes file, YAML or JSON (- for stdin)")
	c.Flags().StringArrayVar(&in.values, "file-value", nil, "KEY=PATH: set attribute KEY to the contents of PATH (repeatable)")
	c.Flags().StringArrayVar(&in.envs, "env-value", nil, "KEY=VAR: set attribute KEY to environment variable VAR, which must be set (repeatable)")
}

func (in *attrInput) read() (map[string]any, error) {
	attrs := map[string]any{}
	if in.file != "" {
		read, err := readAttrs(in.file)
		if err != nil {
			return nil, err
		}
		attrs = read
	} else if len(in.values) == 0 && len(in.envs) == 0 {
		return nil, usagef("give the attributes with -f FILE, --file-value KEY=PATH or --env-value KEY=VAR")
	}
	for _, kv := range in.values {
		key, path, ok := strings.Cut(kv, "=")
		if !ok || key == "" || path == "" {
			return nil, usagef("--file-value takes KEY=PATH, not %q", kv)
		}
		data, err := readInput(path)
		if err != nil {
			return nil, err
		}
		attrs[key] = string(data)
	}
	for _, kv := range in.envs {
		key, name, ok := strings.Cut(kv, "=")
		if !ok || key == "" || name == "" {
			return nil, usagef("--env-value takes KEY=VAR, not %q", kv)
		}
		value, set := os.LookupEnv(name)
		if !set {
			return nil, usagef("--env-value %s: %s is not set", key, name)
		}
		attrs[key] = value
	}
	return attrs, nil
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
