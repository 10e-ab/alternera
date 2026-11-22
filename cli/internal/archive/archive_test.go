package archive

import (
	"archive/zip"
	"bytes"
	"io"
	"testing"

	"gopkg.in/yaml.v3"
)

func TestBuild(t *testing.T) {
	data, err := Build(Contents{
		Environments: []map[string]any{{"name": "staging"}},
		Variables: []map[string]any{
			{"key": "TOKEN", "environment": "staging", "secret": true},
			{"key": "REGION", "global": true, "value": "eu"},
		},
		ReverseSites: []map[string]any{{"name": "api/v1"}, {"name": "api:v1"}},
	}, "test")
	if err != nil {
		t.Fatal(err)
	}
	zr, err := zip.NewReader(bytes.NewReader(data), int64(len(data)))
	if err != nil {
		t.Fatal(err)
	}
	files := map[string][]byte{}
	for _, f := range zr.File {
		rc, _ := f.Open()
		b, _ := io.ReadAll(rc)
		rc.Close()
		files[f.Name] = b
	}
	for _, name := range []string{
		"meta.yaml", "environments/staging.yaml", "variables/staging__TOKEN.yaml",
		"variables/_global__REGION.yaml", "reverse_sites/api_v1.yaml", "reverse_sites/api_v1_2.yaml",
	} {
		if _, ok := files[name]; !ok {
			t.Errorf("missing %s; have %v", name, keys(files))
		}
	}
	var meta map[string]any
	if err := yaml.Unmarshal(files["meta.yaml"], &meta); err != nil {
		t.Fatal(err)
	}
	if meta["format_version"] != FormatVersion {
		t.Errorf("format_version %v", meta["format_version"])
	}
	counts := meta["resource_counts"].(map[string]any)
	if counts["variables"] != 2 || counts["reverse_sites"] != 2 {
		t.Errorf("counts %v", counts)
	}
}

func keys(m map[string][]byte) []string {
	out := []string{}
	for k := range m {
		out = append(out, k)
	}
	return out
}
