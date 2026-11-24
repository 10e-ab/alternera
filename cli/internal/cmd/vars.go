package cmd

import (
	"fmt"
	"os"
	"strings"

	"github.com/spf13/cobra"

	"github.com/10e-ab/alternera_proxy/cli/internal/archive"
	"github.com/10e-ab/alternera_proxy/cli/internal/client"
)

func (a *app) varsCommand() *cobra.Command {
	c := &cobra.Command{
		Use: "vars", Aliases: []string{"var", "variables"},
		Short: "Tenant variables, global or of an environment",
	}

	var env string
	list := &cobra.Command{
		Use: "list", Aliases: []string{"ls"}, Short: "List the variables (secrets masked)",
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			rows, err := a.variables()
			if err != nil {
				return err
			}
			if env != "" {
				kept := rows[:0]
				for _, r := range rows {
					if r["environment"] == env {
						kept = append(kept, r)
					}
				}
				rows = kept
			}
			return a.print(rows, []string{"key", "environment", "is_secret", "display_value", "description"})
		},
	}
	list.Flags().StringVar(&env, "env", "", "only this environment's variables")
	c.AddCommand(list)

	var getEnv string
	get := &cobra.Command{
		Use: "get KEY", Short: "Show one variable, global or (with --env) of an environment (a secret masked)",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			rows, err := a.variables()
			if err != nil {
				return err
			}
			for _, r := range rows {
				if r["key"] == args[0] && r["environment"] == envOrNil(getEnv) {
					return a.printOne(r)
				}
			}
			if getEnv != "" {
				return fmt.Errorf("no variable %s in environment %s", args[0], getEnv)
			}
			return fmt.Errorf("no global variable %s (pass --env for an environment's)", args[0])
		},
	}
	get.Flags().StringVar(&getEnv, "env", "", "the environment (default: the global variable)")
	c.AddCommand(get)

	var setEnv, description, fromFile string
	var secret bool
	set := &cobra.Command{
		Use:   "set KEY [VALUE]",
		Short: "Create or change a variable",
		Long: `set writes one variable, global or (with --env) of an environment. The value
is the argument, else --from-file, else read from the terminal (hidden for
a secret). A description left out keeps the one the variable has, and so
does a secret: --secret=false makes a secret plain.`,
		Args: cobra.RangeArgs(1, 2),
		RunE: func(cmd *cobra.Command, args []string) error {
			key := args[0]
			existing, err := a.variables()
			if err != nil {
				return err
			}
			for _, r := range existing {
				if r["key"] != key || r["environment"] != envOrNil(setEnv) {
					continue
				}
				if d, ok := r["description"].(string); ok && description == "" {
					description = d
				}
				if !cmd.Flags().Changed("secret") && r["is_secret"] == true {
					secret = true
				}
			}

			var value string
			switch {
			case len(args) == 2:
				value = args[1]
			case fromFile != "":
				data, err := readInput(fromFile)
				if err != nil {
					return err
				}
				value = strings.TrimRight(string(data), "\n")
			case secret:
				v, err := a.promptSecret("Value of " + key)
				if err != nil {
					return err
				}
				value = v
			default:
				v, err := a.prompt("Value of " + key)
				if err != nil {
					return err
				}
				value = v
			}

			doc, secrets := variableDoc(setEnv, key, value, description, secret)
			arch, err := archive.Build(archive.Contents{Variables: []map[string]any{doc}}, "alternera cli")
			if err != nil {
				return err
			}
			err = a.runImport(arch, importOptions{
				mode: "update_existing", secrets: secrets, quiet: true,
				include: onlyGroup("variables"),
			})
			if err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "set %s\n", variableLabel(setEnv, key))
			return nil
		},
	}
	set.Flags().StringVar(&setEnv, "env", "", "the environment (default: a global variable)")
	set.Flags().StringVar(&description, "description", "", "what the variable is for")
	set.Flags().StringVar(&fromFile, "from-file", "", "read the value from a file (- for stdin)")
	set.Flags().BoolVar(&secret, "secret", false, "store it as a secret: masked, never exported")

	var unsetEnv string
	unset := &cobra.Command{
		Use: "unset KEY", Short: "Delete a variable",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			rows, err := a.variables()
			if err != nil {
				return err
			}
			for _, r := range rows {
				if r["key"] == args[0] && r["environment"] == envOrNil(unsetEnv) {
					label := variableLabel(unsetEnv, args[0])
					ok, err := a.confirm("Delete variable " + label)
					if err != nil || !ok {
						return orAborted(err)
					}
					if err := a.cli.Delete("/tenants/" + a.tenantID + "/variables/" + fmt.Sprint(r["id"])); err != nil {
						return err
					}
					fmt.Fprintf(a.stderr, "deleted %s\n", label)
					return nil
				}
			}
			return fmt.Errorf("no variable %s", variableLabel(unsetEnv, args[0]))
		},
	}
	unset.Flags().StringVar(&unsetEnv, "env", "", "the environment (default: the global variable)")

	c.AddCommand(set, unset)
	return c
}

// variables lists the tenant's variables with their environment's name.
func (a *app) variables() ([]map[string]any, error) {
	base, cl, err := a.tenantPath("")
	if err != nil {
		return nil, err
	}
	envs, err := cl.List(base+"/environments", nil)
	if err != nil {
		return nil, err
	}
	names := map[string]string{}
	for _, e := range envs {
		names[e.ID] = fmt.Sprint(e.Attributes["name"])
	}
	vars, err := cl.List(base+"/variables", nil)
	if err != nil {
		return nil, err
	}
	return variableRows(vars, names), nil
}

func variableRows(vars []client.Resource, envNames map[string]string) []map[string]any {
	rows := flatten(vars)
	for _, r := range rows {
		r["environment"] = nil
		if r["is_global"] != true {
			if id, ok := r["environment_id"].(string); ok {
				r["environment"] = envNames[id]
			}
		}
	}
	return rows
}

func envOrNil(env string) any {
	if env == "" {
		return nil
	}
	return env
}

func variableLabel(env, key string) string {
	if env == "" {
		return key
	}
	return env + "/" + key
}

// variableDoc is a variable as the archive carries it, with the value of a
// secret moved to the import's secrets.
func variableDoc(env, key, value, description string, secret bool) (map[string]any, map[string]string) {
	doc := map[string]any{"key": key, "global": env == "", "secret": secret}
	if env != "" {
		doc["environment"] = env
	}
	if description != "" {
		doc["description"] = description
	}
	secrets := map[string]string{}
	if secret {
		secrets[variableLabel(env, key)] = value
	} else {
		doc["value"] = value
	}
	return doc, secrets
}

// onlyGroup includes one import group and leaves the others out.
func onlyGroup(group string) map[string]bool {
	include := map[string]bool{}
	for _, g := range importGroups {
		include[g] = g == group
	}
	return include
}

// secretValue reads a secret's value from where a spec points.
func secretValue(v map[string]any) (string, bool, error) {
	if name, ok := v["from_env"].(string); ok && name != "" {
		val, set := os.LookupEnv(name)
		if !set {
			return "", false, usagef("variable %v: environment variable %s is not set", v["key"], name)
		}
		return val, true, nil
	}
	if file, ok := v["from_file"].(string); ok && file != "" {
		data, err := os.ReadFile(file)
		if err != nil {
			return "", false, usagef("variable %v: %v", v["key"], err)
		}
		return strings.TrimRight(string(data), "\n"), true, nil
	}
	if val, ok := v["value"]; ok && val != nil {
		return fmt.Sprint(val), true, nil
	}
	return "", false, nil
}
