// Package config keeps the CLI's contexts: an install's URL, an API key and
// a default tenant, by name, as kubectl keeps clusters.
//
// The file is $ALTERNERA_CONFIG, else $XDG_CONFIG_HOME/alternera/config.yaml,
// else ~/.config/alternera/config.yaml, written with mode 0600 since it
// holds API keys. ALTERNERA_URL, ALTERNERA_TOKEN and ALTERNERA_TENANT
// override the chosen context, for CI.
package config

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"

	"gopkg.in/yaml.v3"
)

// Context is one install the CLI talks to.
type Context struct {
	URL    string `yaml:"url"`
	Token  string `yaml:"token,omitempty"`
	Tenant string `yaml:"tenant,omitempty"`
}

// Config is the whole file.
type Config struct {
	Current  string              `yaml:"current,omitempty"`
	Contexts map[string]*Context `yaml:"contexts,omitempty"`

	path string
}

// Path is where the file is read from and written to.
func Path() (string, error) {
	if p := os.Getenv("ALTERNERA_CONFIG"); p != "" {
		return p, nil
	}
	if dir := os.Getenv("XDG_CONFIG_HOME"); dir != "" {
		return filepath.Join(dir, "alternera", "config.yaml"), nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("finding the home directory: %w", err)
	}
	return filepath.Join(home, ".config", "alternera", "config.yaml"), nil
}

// Load reads the file; a missing file is an empty config.
func Load() (*Config, error) {
	path, err := Path()
	if err != nil {
		return nil, err
	}
	cfg := &Config{Contexts: map[string]*Context{}, path: path}
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return cfg, nil
	}
	if err != nil {
		return nil, fmt.Errorf("reading %s: %w", path, err)
	}
	if err := yaml.Unmarshal(data, cfg); err != nil {
		return nil, fmt.Errorf("reading %s: %w", path, err)
	}
	if cfg.Contexts == nil {
		cfg.Contexts = map[string]*Context{}
	}
	return cfg, nil
}

// Save writes the file, creating its directory, readable by the owner only.
func (c *Config) Save() error {
	if err := os.MkdirAll(filepath.Dir(c.path), 0o700); err != nil {
		return fmt.Errorf("creating %s: %w", filepath.Dir(c.path), err)
	}
	data, err := yaml.Marshal(c)
	if err != nil {
		return err
	}
	if err := os.WriteFile(c.path, data, 0o600); err != nil {
		return fmt.Errorf("writing %s: %w", c.path, err)
	}
	return nil
}

// Names lists the contexts, sorted.
func (c *Config) Names() []string {
	names := make([]string, 0, len(c.Contexts))
	for name := range c.Contexts {
		names = append(names, name)
	}
	sort.Strings(names)
	return names
}

// Resolve returns the context to use: `name` when given, else the current
// one, with the environment's overrides laid over it. With no context at
// all, ALTERNERA_URL alone is enough.
func (c *Config) Resolve(name string) (Context, error) {
	var ctx Context
	if name == "" {
		name = c.Current
	}
	if name != "" {
		found, ok := c.Contexts[name]
		if !ok {
			return ctx, fmt.Errorf("no context named %q (see: alternera context list)", name)
		}
		ctx = *found
	}
	if v := os.Getenv("ALTERNERA_URL"); v != "" {
		ctx.URL = v
	}
	if v := os.Getenv("ALTERNERA_TOKEN"); v != "" {
		ctx.Token = v
	}
	if v := os.Getenv("ALTERNERA_TENANT"); v != "" {
		ctx.Tenant = v
	}
	if ctx.URL == "" {
		return ctx, errors.New("no install to talk to: add one with `alternera context add`, or set ALTERNERA_URL")
	}
	return ctx, nil
}
