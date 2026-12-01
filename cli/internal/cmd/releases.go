package cmd

import (
	"fmt"
	"os"
	"strings"

	"github.com/spf13/cobra"
)

func (a *app) releasesCommand() *cobra.Command {
	c := &cobra.Command{Use: "releases", Aliases: []string{"release"}, Short: "Pipeline releases"}

	c.AddCommand(&cobra.Command{
		Use: "list", Aliases: []string{"ls"}, Short: "List the tenant's releases",
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			base, cl, err := a.tenantPath("/pipeline-releases")
			if err != nil {
				return err
			}
			var out struct {
				Releases []map[string]any `json:"releases"`
			}
			if err := cl.PlainJSONAPI("GET", base, nil, &out); err != nil {
				return err
			}
			return a.print(out.Releases, []string{"number", "version", "name", "state", "activated_at"})
		},
	})

	c.AddCommand(&cobra.Command{
		Use: "get VERSION", Short: "Show a release, by version, #number or id",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			id, base, err := a.findRelease(args[0])
			if err != nil {
				return err
			}
			var out map[string]any
			if err := a.cli.PlainJSONAPI("GET", base+"/"+id, nil, &out); err != nil {
				return err
			}
			return a.printOne(out)
		},
	})

	var version, name, note string
	var pipelines []string
	var activate bool
	create := &cobra.Command{
		Use: "create", Short: "Release the tenant's pipelines as they are now",
		Args: cobra.NoArgs,
		RunE: func(*cobra.Command, []string) error {
			base, cl, err := a.tenantPath("/pipeline-releases")
			if err != nil {
				return err
			}
			body := map[string]any{}
			if version != "" {
				body["version"] = version
			}
			if name != "" {
				body["name"] = name
			}
			if note != "" {
				body["note"] = note
			}
			if len(pipelines) > 0 {
				pbase := "/tenants/" + a.tenantID + "/pipelines"
				ids := make([]string, 0, len(pipelines))
				for _, p := range pipelines {
					rec, err := findRecord(cl, pbase, "name", p)
					if err != nil {
						return fmt.Errorf("pipeline %s: %w", p, err)
					}
					ids = append(ids, rec.ID)
				}
				body["pipeline_ids"] = ids
			}
			var out map[string]any
			if err := cl.PlainJSONAPI("POST", base, body, &out); err != nil {
				return err
			}
			if activate {
				id, _ := out["id"].(string)
				if id == "" {
					return fmt.Errorf("the install answered no id for the new release")
				}
				var active map[string]any
				if err := cl.PlainJSONAPI("POST", base+"/"+id+"/activate", map[string]any{}, &active); err != nil {
					// The release exists: say so, so a rerun activates it
					// rather than making another.
					return fmt.Errorf("created release %v but could not activate it (alternera releases activate %v): %w",
						out["version"], out["version"], err)
				}
				fmt.Fprintf(a.stderr, "activated release %v\n", out["version"])
				// The release as it now stands, active, as `releases
				// activate` prints it: `out` is it as created, still ready.
				if len(active) > 0 {
					out = active
				}
			}
			return a.printOne(out)
		},
	}
	create.Flags().StringVar(&version, "version", "", "the release's version (semver)")
	create.Flags().StringVar(&name, "name", "", "a name for it")
	create.Flags().StringVar(&note, "note", "", "a note")
	create.Flags().StringSliceVar(&pipelines, "pipeline", nil, "release only these pipelines, by name (repeatable)")
	create.Flags().BoolVar(&activate, "activate", false, "make it the one the tenant runs (needs release control on)")
	c.AddCommand(create)

	c.AddCommand(&cobra.Command{
		Use: "activate VERSION", Short: "Make a release the one the tenant runs",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			id, base, err := a.findRelease(args[0])
			if err != nil {
				return err
			}
			ok, err := a.confirm(fmt.Sprintf("Activate release %s", args[0]))
			if err != nil || !ok {
				return orAborted(err)
			}
			var out map[string]any
			if err := a.cli.PlainJSONAPI("POST", base+"/"+id+"/activate", map[string]any{}, &out); err != nil {
				return err
			}
			fmt.Fprintf(a.stderr, "activated release %s\n", args[0])
			return nil
		},
	})

	control := &cobra.Command{
		Use:   "control on|off",
		Short: "Turn release control on or off: with it on, the tenant runs its active release",
		Args:  cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			if args[0] != "on" && args[0] != "off" {
				return usagef("control takes on or off")
			}
			base, cl, err := a.tenantPath("/pipeline-releases")
			if err != nil {
				return err
			}
			body := map[string]any{"release_control": args[0] == "on"}
			if args[0] == "off" {
				ok, err := a.confirm("Turn release control off (the tenant then runs its pipelines as edited)")
				if err != nil || !ok {
					return orAborted(err)
				}
			}
			var out map[string]any
			if err := cl.PlainJSONAPI("POST", base+"/control", body, &out); err != nil {
				return err
			}
			return a.printOne(out)
		},
	}
	c.AddCommand(control)

	var outFile string
	export := &cobra.Command{
		Use: "export VERSION", Short: "Write a release's YAML",
		Args: cobra.ExactArgs(1),
		RunE: func(_ *cobra.Command, args []string) error {
			id, base, err := a.findRelease(args[0])
			if err != nil {
				return err
			}
			var out struct {
				YAML         string `json:"yaml"`
				Masked       bool   `json:"masked"`
				FilesLeftOut []any  `json:"files_left_out"`
			}
			if err := a.cli.PlainJSONAPI("GET", base+"/"+id+"/export", nil, &out); err != nil {
				return err
			}
			if out.Masked {
				fmt.Fprintln(a.stderr, "note: secrets in the release are masked for this key")
			}
			if len(out.FilesLeftOut) > 0 {
				fmt.Fprintf(a.stderr, "note: %d step files were left out\n", len(out.FilesLeftOut))
			}
			if outFile == "" || outFile == "-" {
				_, err = fmt.Fprint(a.stdout, out.YAML)
				return err
			}
			return os.WriteFile(outFile, []byte(out.YAML), 0o644)
		},
	}
	export.Flags().StringVarP(&outFile, "out", "O", "", "file to write (default: stdout)")
	c.AddCommand(export)
	return c
}

// findRelease finds a release by id, version or number.
func (a *app) findRelease(ref string) (id, base string, err error) {
	base, cl, err := a.tenantPath("/pipeline-releases")
	if err != nil {
		return "", "", err
	}
	if uuidRE.MatchString(ref) {
		return ref, base, nil
	}
	var out struct {
		Releases []map[string]any `json:"releases"`
	}
	if err := cl.PlainJSONAPI("GET", base, nil, &out); err != nil {
		return "", "", err
	}
	// "#3" is a number alone; "3" may be either, and naming two releases
	// at once is refused rather than settled by list order.
	number, byNumber := strings.CutPrefix(ref, "#")
	var hits []map[string]any
	for _, r := range out.Releases {
		if (!byNumber && cell(r["version"]) == ref) || cell(r["number"]) == number {
			hits = append(hits, r)
		}
	}
	switch len(hits) {
	case 0:
		return "", "", fmt.Errorf("no release %q", ref)
	case 1:
		return fmt.Sprint(hits[0]["id"]), base, nil
	default:
		return "", "", usagef("%q names release #%s (version %s) and release #%s (version %s): give #N or the id",
			ref, cell(hits[0]["number"]), cell(hits[0]["version"]), cell(hits[1]["number"]), cell(hits[1]["version"]))
	}
}
