package cmd

import (
	"fmt"
	"sort"
	"strings"

	"github.com/spf13/cobra"

	"github.com/10e-ab/alternera_proxy/cli/internal/client"
)

// toolResource is a tenant setting with no JSON:API route, reached through
// the install's MCP tools (client.Tool): the same verbs as the JSON:API
// resources, each a tool. Records are named by `key`; one with no get tool
// is found in the list.
type toolResource struct {
	use     string
	aliases []string
	short   string
	long    string
	key     string // the field a record is named by
	columns []string

	list     string // the tool that lists them
	listKey  string // where its answer holds the rows
	get      string // the tool that reads one, by idArg; "" finds it in the list
	create   string
	update   string // takes idArg beside the changed fields
	delete   string
	idArg    string // the id argument of get, update and delete
	deleteBy string // delete names the record by this field instead (a store's name)
	// keyArg: the tools take the key under this argument instead (a
	// store's name as store).
	keyArg string

	// createAsUpdate: one save tool does both (a trigger's), told apart by idArg.
	createAsUpdate bool
	// row turns a listed record into the flat row the table and get show.
	row func(map[string]any) map[string]any
	// prepare fills in what the file names by name (a trigger's pipeline).
	prepare func(a *app, attrs map[string]any) error
	// extra adds the commands this resource has beyond the verbs.
	extra func(a *app, r toolResource, c *cobra.Command)
}

// noun is one of the kind, as the JSON:API kinds say theirs ("created
// pipeline x"): the first alias is the singular.
func (r toolResource) noun() string {
	if len(r.aliases) > 0 {
		return r.aliases[0]
	}
	return strings.TrimSuffix(r.use, "s")
}

var toolResources = []toolResource{
	{
		use: "auth-profiles", aliases: []string{"auth-profile", "auth"}, short: "Auth profiles: credentials the proxy signs outbound calls with",
		long: `An auth profile holds the credentials a Request step, a trusted
issuer's introspection or a test signs its calls with: OAuth client
credentials or password grant, or a static token. Secrets are write-only:
list and get show them masked.`,
		key: "name", columns: []string{"name", "grant_type", "host_pattern", "port", "enabled"},
		list: "list_auth_profiles", listKey: "auth_profiles", get: "get_auth_profile",
		create: "create_auth_profile", update: "update_auth_profile", delete: "delete_auth_profile",
		idArg: "auth_profile_id",
	},
	{
		use: "issuers", aliases: []string{"issuer", "trusted-issuers"}, short: "Trusted issuers: identity providers whose tokens reverse sites accept",
		key: "name", columns: []string{"name", "kind", "issuer", "audiences", "active"},
		list: "list_trusted_issuers", listKey: "trusted_issuers",
		create: "create_trusted_issuer", update: "update_trusted_issuer", delete: "delete_trusted_issuer",
		idArg: "trusted_issuer_id",
	},
	{
		use: "stores", aliases: []string{"store"}, short: "Pipeline stores and their settings",
		long: `A store is made by the first Store step or Lua store.* call that writes
it; these commands read and change its settings (kind, lifetime, limits,
secret) and its entries. update takes a file of the settings to change;
null puts a limit back to the tenant's default.`,
		key: "name", columns: []string{"name", "kind", "entries", "default_ttl_seconds", "max_entries", "secret", "description"},
		list: "list_stores", listKey: "stores",
		// A store's settings may be saved before anything has written it.
		create: "update_store_config", update: "update_store_config",
		idArg: "store", deleteBy: "name", keyArg: "store",
		row: func(r map[string]any) map[string]any {
			out := map[string]any{"name": r["name"]}
			for _, part := range []string{"config", "stats"} {
				if m, ok := r[part].(map[string]any); ok {
					for k, v := range m {
						out[k] = v
					}
				}
			}
			if note, ok := r["note"]; ok {
				out["note"] = note
			}
			return out
		},
		extra: storeCommands,
	},
	{
		use: "triggers", aliases: []string{"trigger", "schedules"}, short: "Pipeline triggers: schedules, continuous runs and queue consumers",
		long: `A trigger runs a pipeline on a cron, an interval, continuously, or once
per message of a source. A file may name the pipeline by "pipeline" (its
name) instead of "pipeline_id", and the proxy user its runs act as by
"proxy_user" (its display name) instead of "proxy_user_id".`,
		key: "name", columns: []string{"name", "mode", "cron", "interval_ms", "enabled", "placement"},
		list: "list_pipeline_triggers", listKey: "triggers", get: "get_pipeline_trigger",
		create: "save_pipeline_trigger", update: "save_pipeline_trigger", delete: "delete_pipeline_trigger",
		idArg: "trigger_id", createAsUpdate: true,
		prepare: pipelineByName,
		extra: func(a *app, r toolResource, c *cobra.Command) {
			c.AddCommand(&cobra.Command{
				Use: "run NAME", Short: "Run a trigger's pipeline once now",
				Args: cobra.ExactArgs(1),
				RunE: func(_ *cobra.Command, args []string) error {
					cl, err := a.toolClient()
					if err != nil {
						return err
					}
					rec, err := r.find(cl, args[0])
					if err != nil {
						return err
					}
					var out any
					if err := cl.Tool("run_pipeline_trigger_now", map[string]any{"trigger_id": rec["id"]}, &out); err != nil {
						return err
					}
					return a.printOne(out)
				},
			})
		},
	},
}

// toolClient is the client for tool calls, once the install has said the
// key acts in the tenant --tenant (or the context) names: a tool call has
// no tenant argument, so a key bound elsewhere would change another
// tenant's settings.
func (a *app) toolClient() (*client.Client, error) {
	id, err := a.tenant()
	if err != nil {
		return nil, err
	}
	var current struct {
		TenantID   string `json:"tenant_id"`
		TenantName string `json:"tenant_name"`
	}
	if err := a.cli.Tool("get_current_tenant", nil, &current); err != nil {
		return nil, err
	}
	if current.TenantID != id {
		return nil, usagef("this key acts in tenant %q, not the one asked for: sign in for it with `alternera login --for-tenant`",
			current.TenantName)
	}
	return a.cli, nil
}

func (r toolResource) rows(cl *client.Client) ([]map[string]any, error) {
	var answer map[string]any
	if err := cl.Tool(r.list, nil, &answer); err != nil {
		return nil, err
	}
	raw, _ := answer[r.listKey].([]any)
	rows := make([]map[string]any, 0, len(raw))
	for _, e := range raw {
		m, ok := e.(map[string]any)
		if !ok {
			continue
		}
		if r.row != nil {
			m = r.row(m)
		}
		rows = append(rows, m)
	}
	sort.SliceStable(rows, func(i, j int) bool { return cell(rows[i][r.key]) < cell(rows[j][r.key]) })
	return rows, nil
}

// find finds a record by id, else by its key.
func (r toolResource) find(cl *client.Client, ref string) (map[string]any, error) {
	rows, err := r.rows(cl)
	if err != nil {
		return nil, err
	}
	var found []map[string]any
	for _, row := range rows {
		if row["id"] == ref || cell(row[r.key]) == ref {
			found = append(found, row)
		}
	}
	switch len(found) {
	case 1:
		return found[0], nil
	case 0:
		return nil, fmt.Errorf("nothing named %q", ref)
	default:
		return nil, fmt.Errorf("%d are named %q; give the id", len(found), ref)
	}
}

// ref is how update and delete name a record to their tool.
func (r toolResource) ref(rec map[string]any) any {
	if r.deleteBy != "" {
		return rec[r.deleteBy]
	}
	return rec["id"]
}

func (a *app) toolResourceCommand(r toolResource) *cobra.Command {
	c := &cobra.Command{Use: r.use, Aliases: r.aliases, Short: r.short, Long: r.long}

	c.AddCommand(&cobra.Command{
		Use: "list", Aliases: []string{"ls"}, Short: "List them",
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			cl, err := a.toolClient()
			if err != nil {
				return err
			}
			rows, err := r.rows(cl)
			if err != nil {
				return err
			}
			return a.print(rows, r.columns)
		},
	})

	c.AddCommand(&cobra.Command{
		Use: "get NAME", Short: "Show one, by name or id",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			cl, err := a.toolClient()
			if err != nil {
				return err
			}
			rec, err := r.find(cl, args[0])
			if err != nil {
				return err
			}
			if r.get == "" {
				return a.printOne(rec)
			}
			var out any
			if err := cl.Tool(r.get, map[string]any{r.idArg: rec["id"]}, &out); err != nil {
				return err
			}
			return a.printOne(out)
		},
	})

	write := func(name string, attrs map[string]any) error {
		cl, err := a.toolClient()
		if err != nil {
			return err
		}
		if r.prepare != nil {
			if err := r.prepare(a, attrs); err != nil {
				return err
			}
		}
		var existing map[string]any
		if name != "" {
			if existing, err = r.find(cl, name); err != nil {
				return err
			}
		}
		// Read before the key moves to keyArg: a store's name is gone from
		// attrs[r.key] after it.
		label := firstNonEmpty(cell(attrs[r.key]), name)
		if r.keyArg != "" {
			if v, ok := attrs[r.key]; ok {
				delete(attrs, r.key)
				attrs[r.keyArg] = v
			}
		}
		tool := r.create
		if existing != nil {
			tool = r.update
			attrs[r.idArg] = r.ref(existing)
		} else if tool == "" {
			return usagef("%s cannot be created here", r.use)
		}
		var out any
		if err := cl.Tool(tool, attrs, &out); err != nil {
			return err
		}
		verb := "created"
		if existing != nil {
			verb = "updated"
		}
		fmt.Fprintf(a.stderr, "%s %s %s\n", verb, r.noun(), label)
		return nil
	}

	if r.create != "" {
		var in attrInput
		create := &cobra.Command{
			Use: "create -f FILE", Short: "Create one from a YAML or JSON file of fields",
			Args: cobra.NoArgs,
			RunE: func(*cobra.Command, []string) error {
				attrs, err := in.read()
				if err != nil {
					return err
				}
				return write("", attrs)
			},
		}
		in.flags(create)
		c.AddCommand(create)
	}

	if r.update != "" {
		var in attrInput
		update := &cobra.Command{
			Use: "update NAME -f FILE", Short: "Change the fields a file states",
			Args: cobra.ExactArgs(1),
			RunE: func(_ *cobra.Command, args []string) error {
				attrs, err := in.read()
				if err != nil {
					return err
				}
				return write(args[0], attrs)
			},
		}
		in.flags(update)
		c.AddCommand(update)
	}

	if r.create != "" && r.update != "" {
		var in attrInput
		save := &cobra.Command{
			Use:   "save -f FILE",
			Short: "Create one, or change the one the file names: safe to run again",
			Args:  cobra.NoArgs,
			RunE: func(*cobra.Command, []string) error {
				attrs, err := in.read()
				if err != nil {
					return err
				}
				name := cell(attrs[r.key])
				if attrs[r.key] == nil {
					return usagef("the file names no %s", r.key)
				}
				cl, err := a.toolClient()
				if err != nil {
					return err
				}
				if _, err := r.find(cl, name); err != nil {
					if !strings.HasPrefix(err.Error(), "nothing named") {
						return err
					}
					name = ""
				}
				return write(name, attrs)
			},
		}
		in.flags(save)
		c.AddCommand(save)
	}

	if r.delete != "" {
		c.AddCommand(&cobra.Command{
			Use: "delete NAME", Aliases: []string{"rm"}, Short: "Delete one",
			Args: cobra.ExactArgs(1),
			RunE: func(_ *cobra.Command, args []string) error {
				cl, err := a.toolClient()
				if err != nil {
					return err
				}
				rec, err := r.find(cl, args[0])
				if err != nil {
					return err
				}
				ok, err := a.confirm(fmt.Sprintf("Delete %s %q", r.use, cell(rec[r.key])))
				if err != nil || !ok {
					return orAborted(err)
				}
				if err := cl.Tool(r.delete, map[string]any{r.idArg: r.ref(rec)}, nil); err != nil {
					return err
				}
				fmt.Fprintf(a.stderr, "deleted %s %s\n", r.use, cell(rec[r.key]))
				return nil
			},
		})
	}

	if r.extra != nil {
		r.extra(a, r, c)
	}
	return c
}

func storeCommands(a *app, r toolResource, c *cobra.Command) {
	var limit int
	keys := &cobra.Command{
		Use: "keys STORE", Short: "List a store's keys on the instance that answers",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			cl, err := a.toolClient()
			if err != nil {
				return err
			}
			var out map[string]any
			if err := cl.Tool("list_store_keys", map[string]any{"store": args[0], "limit": limit}, &out); err != nil {
				return err
			}
			rows := []map[string]any{}
			for _, k := range listOf(out, "keys", "entries") {
				if m, ok := k.(map[string]any); ok {
					rows = append(rows, m)
				} else {
					rows = append(rows, map[string]any{"key": k})
				}
			}
			return a.print(rows, []string{"key", "bytes", "expires_at"})
		},
	}
	keys.Flags().IntVar(&limit, "limit", 100, "at most this many keys")
	c.AddCommand(keys)

	c.AddCommand(&cobra.Command{
		Use: "entry STORE KEY", Short: "Show one entry of a store",
		Args: cobra.ExactArgs(2),
		RunE: func(_ *cobra.Command, args []string) error {
			cl, err := a.toolClient()
			if err != nil {
				return err
			}
			var out any
			if err := cl.Tool("get_store_entry", map[string]any{"store": args[0], "key": args[1]}, &out); err != nil {
				return err
			}
			return a.printOne(out)
		},
	})

	c.AddCommand(&cobra.Command{
		Use: "clear STORE", Short: "Delete every entry of a store",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			cl, err := a.toolClient()
			if err != nil {
				return err
			}
			ok, err := a.confirm(fmt.Sprintf("Delete every entry of store %q", args[0]))
			if err != nil || !ok {
				return orAborted(err)
			}
			if err := cl.Tool("clear_store", map[string]any{"store": args[0]}, nil); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "cleared store %s\n", args[0])
			return nil
		},
	})
}

// pipelineByName turns a trigger file's "pipeline" (a name) into
// "pipeline_id" and "proxy_user" (a display name) into "proxy_user_id".
func pipelineByName(a *app, attrs map[string]any) error {
	return a.resolveRefs([]nameRef{
		{"pipeline", "/pipelines", "name"},
		{"proxy_user", "/proxy-users", "display_name"},
	}, attrs)
}

func listOf(m map[string]any, keys ...string) []any {
	for _, k := range keys {
		if l, ok := m[k].([]any); ok {
			return l
		}
	}
	return nil
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if v != "" && v != "-" {
			return v
		}
	}
	return ""
}
