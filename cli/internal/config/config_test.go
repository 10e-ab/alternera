package config

import (
	"os"
	"path/filepath"
	"testing"
)

func TestSaveLoadAndResolve(t *testing.T) {
	path := filepath.Join(t.TempDir(), "sub", "config.yaml")
	t.Setenv("ALTERNERA_CONFIG", path)
	t.Setenv("ALTERNERA_URL", "")
	t.Setenv("ALTERNERA_TOKEN", "")
	t.Setenv("ALTERNERA_TENANT", "")

	cfg, err := Load()
	if err != nil {
		t.Fatal(err)
	}
	cfg.Contexts["prod"] = &Context{URL: "https://prod.example.com", Token: "k1", Tenant: "acme"}
	cfg.Current = "prod"
	if err := cfg.Save(); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("mode %v, want 0600: the file holds API keys", info.Mode().Perm())
	}

	cfg, err = Load()
	if err != nil {
		t.Fatal(err)
	}
	ctx, err := cfg.Resolve("")
	if err != nil {
		t.Fatal(err)
	}
	if ctx.URL != "https://prod.example.com" || ctx.Token != "k1" || ctx.Tenant != "acme" {
		t.Fatalf("got %+v", ctx)
	}

	t.Setenv("ALTERNERA_TOKEN", "from-env")
	ctx, _ = cfg.Resolve("prod")
	if ctx.Token != "from-env" {
		t.Fatalf("ALTERNERA_TOKEN did not override: %+v", ctx)
	}

	if _, err := cfg.Resolve("missing"); err == nil {
		t.Fatal("an unknown context resolved")
	}
}

func TestResolveFromEnvironmentAlone(t *testing.T) {
	t.Setenv("ALTERNERA_CONFIG", filepath.Join(t.TempDir(), "none.yaml"))
	t.Setenv("ALTERNERA_URL", "http://localhost:4000")
	cfg, err := Load()
	if err != nil {
		t.Fatal(err)
	}
	ctx, err := cfg.Resolve("")
	if err != nil || ctx.URL != "http://localhost:4000" {
		t.Fatalf("got %+v, %v", ctx, err)
	}
	t.Setenv("ALTERNERA_URL", "")
	if _, err := cfg.Resolve(""); err == nil {
		t.Fatal("resolved with no URL at all")
	}
}
