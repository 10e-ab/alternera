package cmd

import (
	"fmt"
	"sort"

	"github.com/spf13/cobra"
)

// apiCommands adds to `apis` what the JSON:API does not offer: importing an
// OpenAPI file, changing a definition's hosts and fields, releasing it and
// listing its releases. They go through the install's MCP tools.
func (a *app) apiCommands(c *cobra.Command) {
	var file, namespace, basePath, site string
	var hosts []string
	imp := &cobra.Command{
		Use:   "import NAME -f OPENAPI_FILE",
		Short: "Import an OpenAPI 3.0 or 3.1 file as an API definition, or over the one of that name",
		Long: `import stores the file as the definition NAME: a new one, or the one of
that name, whose schemas the file then replaces (its components.schemas
become registry schemas under --namespace). --host and --base-path say
where it is served; on an existing definition they are set when they
differ from what it has. Release it with ` + "`alternera apis release`.",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			text, err := readInput(file)
			if err != nil {
				return err
			}
			cl, err := a.toolClient()
			if err != nil {
				return err
			}
			in := map[string]any{"name": args[0], "text": string(text)}
			setIf(in, "namespace", namespace)
			setIf(in, "base_path", basePath)
			setIf(in, "reverse_site_id", site)
			if len(hosts) > 0 {
				in["hosts"] = hosts
			}
			var out map[string]any
			if err := cl.Tool("import_api_definition", in, &out); err != nil {
				return err
			}
			// An import sets the hosts of a new definition only.
			if len(hosts) > 0 {
				var stored map[string]any
				if err := cl.Tool("get_api_definition", map[string]any{"name": args[0]}, &stored); err != nil {
					return err
				}
				if !sameStrings(stored["hosts"], hosts) {
					if err := cl.Tool("save_api_definition", map[string]any{"name": args[0], "hosts": hosts}, nil); err != nil {
						return err
					}
				}
			}
			fmt.Fprintf(a.stderr, "imported API definition %s\n", args[0])
			return a.printOne(out)
		},
	}
	imp.Flags().StringVarP(&file, "file", "f", "", "the OpenAPI file, YAML or JSON (- for stdin)")
	_ = imp.MarkFlagRequired("file")
	imp.Flags().StringVar(&namespace, "namespace", "", "the registry namespace its schemas go under (needed for a new definition)")
	imp.Flags().StringArrayVar(&hosts, "host", nil, "a host it is served on (repeatable)")
	imp.Flags().StringVar(&basePath, "base-path", "", "the path it is served under")
	imp.Flags().StringVar(&site, "site", "", "the reverse site id it follows, instead of hosts")
	c.AddCommand(imp)

	var in attrInput
	update := &cobra.Command{
		Use:   "update NAME -f FILE",
		Short: "Change a definition's fields: hosts, base_path, namespace, description, labels, source",
		Args:  cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			attrs, err := in.read()
			if err != nil {
				return err
			}
			cl, err := a.toolClient()
			if err != nil {
				return err
			}
			attrs["name"] = args[0]
			if err := cl.Tool("save_api_definition", attrs, nil); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "updated API definition %s\n", args[0])
			return nil
		},
	}
	in.flags(update)
	c.AddCommand(update)

	var version, notes string
	release := &cobra.Command{
		Use:   "release NAME",
		Short: "Release a definition as stored, under --version (default: the install's next)",
		Args:  cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			cl, err := a.toolClient()
			if err != nil {
				return err
			}
			in := map[string]any{"name": args[0]}
			setIf(in, "version", version)
			setIf(in, "notes", notes)
			var out any
			if err := cl.Tool("release_api_definition", in, &out); err != nil {
				return err
			}
			return a.printOne(out)
		},
	}
	release.Flags().StringVar(&version, "version", "", "MAJOR.MINOR.PATCH")
	release.Flags().StringVar(&notes, "notes", "", "release notes")
	c.AddCommand(release)

	c.AddCommand(&cobra.Command{
		Use:   "releases NAME",
		Short: "List a definition's releases, newest first",
		Args:  cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			cl, err := a.toolClient()
			if err != nil {
				return err
			}
			var out map[string]any
			if err := cl.Tool("list_api_definition_releases", map[string]any{"name": args[0]}, &out); err != nil {
				return err
			}
			if a.output != "table" && a.output != "" {
				return a.printOne(out)
			}
			rows := []map[string]any{}
			for _, r := range listOf(out, "releases") {
				if m, ok := r.(map[string]any); ok {
					rows = append(rows, m)
				}
			}
			if changed, _ := out["changed_since_newest"].(bool); changed {
				fmt.Fprintln(a.stderr, "the stored definition differs from its newest release")
			}
			return a.print(rows, []string{"version", "revision", "released_at", "notes"})
		},
	})

	c.AddCommand(&cobra.Command{
		Use:   "activate NAME VERSION",
		Short: "Make a release the definition's Active version",
		Args:  cobra.ExactArgs(2),
		RunE: func(_ *cobra.Command, args []string) error {
			cl, err := a.toolClient()
			if err != nil {
				return err
			}
			if err := cl.Tool("make_api_definition_version_active", map[string]any{"name": args[0], "version": args[1]}, nil); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "%s %s is the Active version\n", args[0], args[1])
			return nil
		},
	})
}

func setIf(m map[string]any, key, value string) {
	if value != "" {
		m[key] = value
	}
}

func sameStrings(stored any, want []string) bool {
	list, _ := stored.([]any)
	have := make([]string, 0, len(list))
	for _, v := range list {
		have = append(have, fmt.Sprint(v))
	}
	w := append([]string(nil), want...)
	sort.Strings(have)
	sort.Strings(w)
	return fmt.Sprint(have) == fmt.Sprint(w)
}
