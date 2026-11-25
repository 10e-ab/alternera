package cmd

import (
	"errors"
	"fmt"
	"net/url"
	"strings"

	"github.com/spf13/cobra"

	"github.com/10e-ab/alternera_proxy/cli/internal/client"
	"github.com/10e-ab/alternera_proxy/cli/internal/config"
)

func (a *app) contextCommand() *cobra.Command {
	c := &cobra.Command{
		Use:   "context",
		Short: "Installs this CLI talks to (URL, API key, default tenant)",
	}

	var addURL, addToken, addTenant string
	add := &cobra.Command{
		Use: "add NAME --url URL", Short: "Add or change a context and make it current",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			cfg, err := config.Load()
			if err != nil {
				return err
			}
			ctx, ok := cfg.Contexts[args[0]]
			if !ok {
				ctx = &config.Context{}
				cfg.Contexts[args[0]] = ctx
			}
			if addURL != "" {
				u, err := url.Parse(addURL)
				if err != nil || u.Scheme == "" || u.Host == "" {
					return usagef("--url must be an absolute URL such as https://proxy.example.com")
				}
				ctx.URL = strings.TrimRight(addURL, "/")
			}
			if ctx.URL == "" {
				return usagef("--url is required for a new context")
			}
			if addToken != "" {
				ctx.Token = addToken
			}
			if addTenant != "" {
				ctx.Tenant = addTenant
			}
			cfg.Current = args[0]
			if err := cfg.Save(); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "context %q is current (%s)\n", args[0], ctx.URL)
			return nil
		},
	}
	add.Flags().StringVar(&addURL, "url", "", "the install's base URL, e.g. https://proxy.example.com")
	add.Flags().StringVar(&addToken, "token", "", "an API key (else: alternera login)")
	add.Flags().StringVar(&addTenant, "default-tenant", "", "the tenant commands act in by default")

	use := &cobra.Command{
		Use: "use NAME", Short: "Make a context current",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			cfg, err := config.Load()
			if err != nil {
				return err
			}
			if _, ok := cfg.Contexts[args[0]]; !ok {
				return usagef("no context named %q", args[0])
			}
			cfg.Current = args[0]
			return cfg.Save()
		},
	}

	list := &cobra.Command{
		Use: "list", Aliases: []string{"ls"}, Short: "List the contexts",
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			cfg, err := config.Load()
			if err != nil {
				return err
			}
			rows := []map[string]any{}
			for _, name := range cfg.Names() {
				ctx := cfg.Contexts[name]
				current := ""
				if name == cfg.Current {
					current = "*"
				}
				rows = append(rows, map[string]any{
					"current": current, "name": name, "url": ctx.URL,
					"tenant": ctx.Tenant, "signed_in": ctx.Token != "",
				})
			}
			return a.print(rows, []string{"current", "name", "url", "tenant", "signed_in"})
		},
	}

	del := &cobra.Command{
		Use: "delete NAME", Aliases: []string{"rm"}, Short: "Forget a context and its API key",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			cfg, err := config.Load()
			if err != nil {
				return err
			}
			if _, ok := cfg.Contexts[args[0]]; !ok {
				return usagef("no context named %q", args[0])
			}
			delete(cfg.Contexts, args[0])
			if cfg.Current == args[0] {
				cfg.Current = ""
			}
			return cfg.Save()
		},
	}

	show := &cobra.Command{
		Use: "show", Short: "Show the context in use, without its key",
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			if _, err := a.client(); err != nil {
				return err
			}
			name := a.contextName
			if name == "" {
				name = a.cfg.Current
			}
			return a.printOne(map[string]any{
				"name": name, "url": a.ctx.URL, "tenant": a.ctx.Tenant,
				"signed_in": a.ctx.Token != "",
			})
		},
	}

	c.AddCommand(add, use, list, del, show)
	return c
}

func (a *app) loginCommand() *cobra.Command {
	var email, tenant string
	var days int
	c := &cobra.Command{
		Use:   "login",
		Short: "Sign in with an email and password and store a new API key in the context",
		Long: `login trades an email and password for an API key (POST /api/auth/api-keys)
and stores it in the context. The key gets your role in the tenant; a super
admin signing in without --tenant gets a super admin key.

The password is read from the terminal, or from ALTERNERA_PASSWORD.`,
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			cl, err := a.client()
			if err != nil {
				return err
			}
			_, ctx, err := a.contextToStoreIn("login")
			if err != nil {
				return err
			}
			if email == "" {
				if email, err = a.prompt("Email"); err != nil {
					return err
				}
			}
			password := getenv("ALTERNERA_PASSWORD")
			if password == "" {
				if password, err = a.promptSecret("Password"); err != nil {
					return err
				}
			}
			if tenant == "" {
				tenant = a.tenantFlag
			}
			if tenant == "" {
				tenant = a.ctx.Tenant
			}
			host := hostname()
			body := map[string]any{
				"email": email, "password": password, "tenant": tenant,
				"name": "alternera cli (" + host + ")", "expires_in_days": days,
			}
			var out struct {
				Data struct {
					APIKey    string `json:"api_key"`
					ExpiresAt string `json:"expires_at"`
					Role      string `json:"role"`
					TenantID  string `json:"tenant_id"`
				} `json:"data"`
			}
			anon := client.New(cl.BaseURL, "")
			if err := anon.JSON("POST", "/api/auth/api-keys", body, &out); err != nil {
				// Here a 401 is the sign-in refused, not a stored key.
				var apiErr *client.APIError
				if errors.As(err, &apiErr) && client.IsAuth(err) {
					return fmt.Errorf("sign-in refused: %s", apiErr.Message)
				}
				return err
			}

			ctx.Token = out.Data.APIKey
			if out.Data.TenantID != "" {
				ctx.Tenant = out.Data.TenantID
			}
			if err := a.cfg.Save(); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "signed in to %s as %s (%s key, expires %s)\n",
				cl.BaseURL, email, out.Data.Role, out.Data.ExpiresAt)
			return nil
		},
	}
	c.Flags().StringVar(&email, "email", "", "the account's email (asked for when left out)")
	c.Flags().StringVar(&tenant, "for-tenant", "", "the tenant the key is for, by name, slug or id (default: --tenant, else the context's)")
	c.Flags().IntVar(&days, "expires-in-days", 90, "how long the key lives, 1 to 365 days")
	return c
}

// contextToStoreIn is the stored context a command that keeps a new key
// writes it to: --context, else the current one. Called after a.client().
// ALTERNERA_URL pointing elsewhere is refused, since the key is for the
// install the request went to and would be kept beside another's URL.
func (a *app) contextToStoreIn(what string) (string, *config.Context, error) {
	name := a.contextName
	if name == "" {
		name = a.cfg.Current
	}
	if name == "" {
		return "", nil, usagef("%s stores the key in a context: add one first with `alternera context add`", what)
	}
	ctx, ok := a.cfg.Contexts[name]
	if !ok {
		return "", nil, usagef("no context named %q (see: alternera context list)", name)
	}
	if ctx.URL != a.ctx.URL {
		return "", nil, usagef("ALTERNERA_URL is %s but context %s is for %s: %s would keep the key beside the wrong install's URL",
			a.ctx.URL, name, ctx.URL, what)
	}
	return name, ctx, nil
}

func (a *app) versionCommand() *cobra.Command {
	return &cobra.Command{
		Use: "version", Short: "Show this CLI's version and the install's",
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			fmt.Fprintf(a.stdout, "alternera %s\n", client.Version)
			cl, err := a.client()
			if err != nil {
				// No install configured: the CLI's own version is the answer.
				return nil
			}
			var health struct {
				Version string `json:"version"`
			}
			if err := cl.JSON("GET", "/api/system/health", nil, &health); err != nil {
				return err
			}
			fmt.Fprintf(a.stdout, "install %s (%s)\n", health.Version, cl.BaseURL)
			if client.Version != "dev" && health.Version != "" && health.Version != client.Version {
				fmt.Fprintln(a.stderr, "warning: the CLI and the install differ in version, and neither keeps compatibility with another; use a CLI of the install's version")
			}
			return nil
		},
	}
}
