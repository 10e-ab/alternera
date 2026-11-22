package cmd

import (
	"errors"
	"net/url"
	"os"

	"github.com/10e-ab/alternera_proxy/cli/internal/client"
)

func getenv(key string) string { return os.Getenv(key) }

func hostname() string {
	h, err := os.Hostname()
	if err != nil || h == "" {
		return "unknown host"
	}
	return h
}

func asAPI(err error, target **client.APIError) bool { return errors.As(err, target) }

func urlEscape(s string) string { return url.PathEscape(s) }
