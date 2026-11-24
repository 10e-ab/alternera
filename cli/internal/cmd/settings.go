package cmd

import (
	"fmt"
	"sort"
	"strings"

	"github.com/spf13/cobra"
)

// settingsCommand reads and changes the tenant's settings, group by group,
// as the tenant admin page does: each group is one update_tenant_<group>
// tool.
func (a *app) settingsCommand() *cobra.Command {
	c := &cobra.Command{
		Use: "settings", Aliases: []string{"setting"},
		Short: "The tenant's settings, by group (protocol, masking, recording, retention, …)",
	}

	read := func() (map[string]any, error) {
		cl, err := a.toolClient()
		if err != nil {
			return nil, err
		}
		var all map[string]any
		if err := cl.Tool("get_tenant_settings", nil, &all); err != nil {
			return nil, err
		}
		return all, nil
	}
	groups := func(all map[string]any) []string {
		var names []string
		for k, v := range all {
			if _, ok := v.(map[string]any); ok {
				names = append(names, k)
			}
		}
		sort.Strings(names)
		return names
	}

	c.AddCommand(&cobra.Command{
		Use: "list", Aliases: []string{"ls"}, Short: "List the groups and how many settings each has",
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			all, err := read()
			if err != nil {
				return err
			}
			rows := []map[string]any{}
			for _, g := range groups(all) {
				rows = append(rows, map[string]any{"group": dashed(g), "settings": len(all[g].(map[string]any))})
			}
			return a.print(rows, []string{"group", "settings"})
		},
	})

	c.AddCommand(&cobra.Command{
		Use: "get [GROUP]", Short: "Show every setting, or one group's",
		Args: cobra.MaximumNArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			all, err := read()
			if err != nil {
				return err
			}
			if len(args) == 0 {
				return a.printOne(all)
			}
			group, ok := all[underscored(args[0])].(map[string]any)
			if !ok {
				return usagef("no settings group %q: one of %s", args[0], strings.Join(dashedAll(groups(all)), ", "))
			}
			return a.printOne(group)
		},
	})

	var in attrInput
	set := &cobra.Command{
		Use:   "set GROUP -f FILE",
		Short: "Change the settings of one group that a file states",
		Long: `set changes the settings a YAML or JSON file states in one group, as
` + "`alternera settings get GROUP`" + ` shows them; the rest stay. For example:

  alternera settings set protocol -f protocol.yaml
  # protocol.yaml
  ssl_verification_mode: verify_peer_custom_ca`,
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			attrs, err := in.read()
			if err != nil {
				return err
			}
			cl, err := a.toolClient()
			if err != nil {
				return err
			}
			group := underscored(args[0])
			var out any
			if err := cl.Tool("update_tenant_"+group, attrs, &out); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "updated settings %s\n", dashed(group))
			return nil
		},
	}
	in.flags(set)
	c.AddCommand(set)
	return c
}

func underscored(s string) string { return strings.ReplaceAll(s, "-", "_") }
func dashed(s string) string      { return strings.ReplaceAll(s, "_", "-") }

func dashedAll(names []string) []string {
	out := make([]string, len(names))
	for i, n := range names {
		out[i] = dashed(n)
	}
	return out
}
