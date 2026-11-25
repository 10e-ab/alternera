package cmd

import (
	"fmt"
	"net/url"
	"strings"

	"github.com/spf13/cobra"

	"github.com/10e-ab/alternera_proxy/cli/internal/config"
)

func (a *app) tenantsCommand() *cobra.Command {
	c := &cobra.Command{Use: "tenants", Aliases: []string{"tenant"}, Short: "Tenants (creating one needs a super admin key)"}

	c.AddCommand(&cobra.Command{
		Use: "list", Aliases: []string{"ls"}, Short: "List the tenants this key sees",
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			cl, err := a.client()
			if err != nil {
				return err
			}
			rows, err := cl.List("/tenants", nil)
			if err != nil {
				return err
			}
			return a.print(flatten(rows), []string{"id", "name", "slug"})
		},
	})

	c.AddCommand(&cobra.Command{
		Use: "get NAME", Short: "Show a tenant, by name, slug or id",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			cl, err := a.client()
			if err != nil {
				return err
			}
			id, err := findTenant(cl, args[0])
			if err != nil {
				return err
			}
			rec, err := cl.Get("/tenants/" + id)
			if err != nil {
				return err
			}
			return a.printOne(flat(rec))
		},
	})

	var slug string
	create := &cobra.Command{
		Use: "create NAME", Short: "Create a tenant",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			cl, err := a.client()
			if err != nil {
				return err
			}
			body := map[string]any{"name": args[0]}
			if slug != "" {
				body["slug"] = slug
			}
			var out struct {
				Data map[string]any `json:"data"`
			}
			if err := cl.JSON("POST", "/api/admin/tenants", body, &out); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "created tenant %s\n", args[0])
			return a.printOne(out.Data)
		},
	}
	create.Flags().StringVar(&slug, "slug", "", "the tenant's slug (default: made from the name)")
	c.AddCommand(create)

	var newName, newSlug string
	update := &cobra.Command{
		Use: "update NAME", Short: "Rename a tenant or change its slug (the slug needs a super admin key)",
		Args: cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			attrs := map[string]any{}
			if cmd.Flags().Changed("name") {
				attrs["name"] = newName
			}
			if cmd.Flags().Changed("slug") {
				attrs["slug"] = newSlug
			}
			if len(attrs) == 0 {
				return usagef("give --name or --slug")
			}
			cl, err := a.client()
			if err != nil {
				return err
			}
			id, err := findTenant(cl, args[0])
			if err != nil {
				return err
			}
			rec, err := cl.Get("/tenants/" + id)
			if err != nil {
				return err
			}
			// Nothing to change is nothing sent, so a setup script may run it
			// again under a key that could not make the change.
			for k, v := range attrs {
				if rec.Attributes[k] == v {
					delete(attrs, k)
				}
			}
			if len(attrs) == 0 {
				fmt.Fprintf(a.stderr, "tenant %s: nothing to change\n", args[0])
				return nil
			}
			if _, _, err := cl.Update("/tenants/"+id+"/basic", "tenant", id, attrs); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "updated tenant %s\n", args[0])
			return nil
		},
	}
	update.Flags().StringVar(&newName, "name", "", "the tenant's new name")
	update.Flags().StringVar(&newSlug, "slug", "", "the tenant's new slug")
	c.AddCommand(update)

	for _, verb := range []string{"disable", "enable"} {
		verb := verb
		c.AddCommand(&cobra.Command{
			Use: verb + " NAME",
			Short: map[string]string{
				"disable": "Disable a tenant: its traffic is refused, its users are signed out (super admin)",
				"enable":  "Enable a disabled tenant (super admin)",
			}[verb],
			Args: cobra.ExactArgs(1),
			RunE: func(_ *cobra.Command, args []string) error {
				cl, err := a.client()
				if err != nil {
					return err
				}
				id, err := findTenant(cl, args[0])
				if err != nil {
					return err
				}
				if verb == "disable" {
					ok, err := a.confirm(fmt.Sprintf("Disable tenant %q", args[0]))
					if err != nil || !ok {
						return orAborted(err)
					}
				}
				attrs := map[string]any{"disabled": verb == "disable"}
				if _, _, err := cl.Update("/tenants/"+id+"/basic", "tenant", id, attrs); err != nil {
					return err
				}
				fmt.Fprintf(a.stderr, "%sd tenant %s\n", verb, args[0])
				return nil
			},
		})
	}

	c.AddCommand(&cobra.Command{
		Use: "delete NAME", Aliases: []string{"rm"},
		Short: "Delete a tenant; it must be disabled and empty first",
		Args:  cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			cl, err := a.client()
			if err != nil {
				return err
			}
			id, err := findTenant(cl, args[0])
			if err != nil {
				return err
			}
			ok, err := a.confirm(fmt.Sprintf("Delete tenant %q and everything in it", args[0]))
			if err != nil || !ok {
				return orAborted(err)
			}
			if err := cl.Delete("/tenants/" + id); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "deleted tenant %s\n", args[0])
			return nil
		},
	})
	return c
}

func (a *app) usersCommand() *cobra.Command {
	c := &cobra.Command{Use: "users", Aliases: []string{"user"}, Short: "Accounts that sign in to the install (super admin)"}

	var name string
	create := &cobra.Command{
		Use:   "create EMAIL",
		Short: "Create an account; the password comes from ALTERNERA_PASSWORD or the terminal",
		Args:  cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			cl, err := a.client()
			if err != nil {
				return err
			}
			password := getenv("ALTERNERA_PASSWORD")
			if password == "" {
				if password, err = a.promptSecret("Password for " + args[0]); err != nil {
					return err
				}
			}
			body := map[string]any{"email": args[0], "password": password}
			if name != "" {
				body["name"] = name
			}
			var out struct {
				Data map[string]any `json:"data"`
			}
			if err := cl.JSON("POST", "/api/admin/users", body, &out); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "created user %s\n", args[0])
			return a.printOne(out.Data)
		},
	}
	create.Flags().StringVar(&name, "name", "", "the user's display name")
	c.AddCommand(create)

	users := func() ([]map[string]any, error) {
		cl, err := a.client()
		if err != nil {
			return nil, err
		}
		var out struct {
			Data []map[string]any `json:"data"`
		}
		if err := cl.JSON("GET", "/api/admin/users", nil, &out); err != nil {
			return nil, err
		}
		return out.Data, nil
	}
	c.AddCommand(&cobra.Command{
		Use: "list", Aliases: []string{"ls"}, Short: "List the accounts",
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			rows, err := users()
			if err != nil {
				return err
			}
			return a.print(rows, []string{"email", "name", "super_admin", "disabled"})
		},
	})
	c.AddCommand(&cobra.Command{
		Use: "get EMAIL", Short: "Show one account, by email or id",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			rows, err := users()
			if err != nil {
				return err
			}
			for _, r := range rows {
				if strings.EqualFold(fmt.Sprint(r["email"]), strings.TrimSpace(args[0])) || r["id"] == args[0] {
					return a.printOne(r)
				}
			}
			return fmt.Errorf("no account %s", args[0])
		},
	})
	return c
}

func (a *app) membersCommand() *cobra.Command {
	c := &cobra.Command{
		Use: "members", Aliases: []string{"member"},
		Short: "Who may sign in to the tenant, with which role (tenant_admin, test_admin, log_viewer)",
	}

	c.AddCommand(&cobra.Command{
		Use: "list", Aliases: []string{"ls"}, Short: "List the tenant's members",
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			rows, err := a.members()
			if err != nil {
				return err
			}
			return a.print(rows, []string{"email", "role", "disabled"})
		},
	})

	c.AddCommand(&cobra.Command{
		Use: "get EMAIL", Short: "Show one member's role",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			rows, err := a.members()
			if err != nil {
				return err
			}
			for _, r := range rows {
				if strings.EqualFold(fmt.Sprint(r["email"]), strings.TrimSpace(args[0])) {
					return a.printOne(r)
				}
			}
			return fmt.Errorf("%s is not a member of this tenant", args[0])
		},
	})

	put := func(verb string) *cobra.Command {
		return &cobra.Command{
			Use: verb + " EMAIL ROLE", Short: map[string]string{
				"add": "Add a member", "set-role": "Change a member's role",
			}[verb],
			Args: cobra.ExactArgs(2),
			RunE: func(_ *cobra.Command, args []string) error {
				base, cl, err := a.tenantPath("")
				if err != nil {
					return err
				}
				path := "/api" + base + "/members/" + url.PathEscape(args[0])
				if err := cl.JSON("PUT", path, map[string]any{"role": args[1]}, nil); err != nil {
					return err
				}
				fmt.Fprintf(a.stderr, "%s is %s\n", args[0], args[1])
				return nil
			},
		}
	}
	c.AddCommand(put("add"), put("set-role"))

	c.AddCommand(&cobra.Command{
		Use: "remove EMAIL", Aliases: []string{"rm"}, Short: "Remove a member",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			base, cl, err := a.tenantPath("")
			if err != nil {
				return err
			}
			ok, err := a.confirm(fmt.Sprintf("Remove %s from the tenant", args[0]))
			if err != nil || !ok {
				return orAborted(err)
			}
			if err := cl.JSON("DELETE", "/api"+base+"/members/"+url.PathEscape(args[0]), nil, nil); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "removed %s\n", args[0])
			return nil
		},
	})
	return c
}

// members lists the tenant's members as {email, role, disabled}.
func (a *app) members() ([]map[string]any, error) {
	base, cl, err := a.tenantPath("")
	if err != nil {
		return nil, err
	}
	var out struct {
		Data []map[string]any `json:"data"`
	}
	if err := cl.JSON("GET", "/api"+base+"/members", nil, &out); err != nil {
		return nil, err
	}
	return out.Data, nil
}

func (a *app) apiKeysCommand() *cobra.Command {
	c := &cobra.Command{Use: "api-keys", Aliases: []string{"api-key"}, Short: "Your own API keys (with a key that has no tenant)"}
	keys := func() ([]map[string]any, error) {
		cl, err := a.client()
		if err != nil {
			return nil, err
		}
		var out struct {
			Data []map[string]any `json:"data"`
		}
		if err := cl.JSON("GET", "/api/admin/api-keys", nil, &out); err != nil {
			return nil, err
		}
		return out.Data, nil
	}
	c.AddCommand(&cobra.Command{
		Use: "list", Aliases: []string{"ls"}, Short: "List your keys, without their secrets",
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			rows, err := keys()
			if err != nil {
				return err
			}
			return a.print(rows, []string{"id", "name", "role", "tenant_id", "expires_at", "disabled"})
		},
	})
	c.AddCommand(&cobra.Command{
		Use: "get NAME", Short: "Show one of your keys, by name or id",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			rows, err := keys()
			if err != nil {
				return err
			}
			var found []map[string]any
			for _, r := range rows {
				if r["id"] == args[0] {
					return a.printOne(r)
				}
				if r["name"] == args[0] {
					found = append(found, r)
				}
			}
			switch len(found) {
			case 0:
				return fmt.Errorf("you have no API key named %s", args[0])
			case 1:
				return a.printOne(found[0])
			default:
				return fmt.Errorf("%d of your keys are named %s; give its id", len(found), args[0])
			}
		},
	})
	var tenant, name string
	var days int
	var use bool
	create := &cobra.Command{
		Use:   "create",
		Short: "Make a key of your own for a tenant (POST /api/admin/api-keys)",
		Long: `create makes an API key for a tenant you are a member of, with your role
there, from a key with no tenant: the super admin key the server's console
mints, say. It is how a setup script gets a key for a tenant without a
password. The key is shown once; --use stores it in the context instead.`,
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			cl, err := a.client()
			if err != nil {
				return err
			}
			if tenant == "" {
				tenant = a.tenantFlag
			}
			if tenant == "" {
				tenant = a.ctx.Tenant
			}
			if tenant == "" {
				return usagef("name the tenant the key is for with --for-tenant")
			}
			var ctxName string
			var ctx *config.Context
			if use {
				if ctxName, ctx, err = a.contextToStoreIn("--use"); err != nil {
					return err
				}
			}
			if name == "" {
				name = "alternera cli (" + hostname() + ")"
			}
			body := map[string]any{"tenant": tenant, "name": name, "expires_in_days": days}
			var out struct {
				Data map[string]any `json:"data"`
			}
			if err := cl.JSON("POST", "/api/admin/api-keys", body, &out); err != nil {
				return err
			}
			if !use {
				return a.printOne(out.Data)
			}
			ctx.Token, _ = out.Data["api_key"].(string)
			ctx.Tenant, _ = out.Data["tenant_id"].(string)
			if err := a.cfg.Save(); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "context %s now uses a %v key for tenant %v (expires %v)\n",
				ctxName, out.Data["role"], out.Data["tenant_id"], out.Data["expires_at"])
			return nil
		},
	}
	create.Flags().StringVar(&tenant, "for-tenant", "", "the tenant the key is for, by name, slug or id (default: --tenant, else the context's)")
	create.Flags().StringVar(&name, "name", "", "the key's name (default: alternera cli and this host's name)")
	create.Flags().IntVar(&days, "expires-in-days", 90, "how long the key lives, 1 to 365 days")
	create.Flags().BoolVar(&use, "use", false, "store the key in the context rather than show it")
	c.AddCommand(create)
	return c
}
