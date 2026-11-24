// Package client speaks an Alternera install's HTTP APIs: the JSON:API
// under /api/json, the export and import endpoints, and the few plain JSON
// endpoints the CLI needs (sign-in for a key, tenants, users, members).
package client

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// Version is the CLI's version, set at build time with
// -ldflags "-X github.com/10e-ab/alternera_proxy/cli/internal/client.Version=…".
var Version = "dev"

// Client is one install, with or without an API key.
type Client struct {
	BaseURL string
	Token   string
	HTTP    *http.Client
}

// New returns a client for the install at baseURL.
func New(baseURL, token string) *Client {
	return &Client{
		BaseURL: strings.TrimRight(baseURL, "/"),
		Token:   token,
		HTTP:    &http.Client{Timeout: 5 * time.Minute},
	}
}

// APIError is an answer the install gave with a status of 400 or more.
type APIError struct {
	Status  int
	Message string
}

func (e *APIError) Error() string {
	return fmt.Sprintf("%s (HTTP %d)", e.Message, e.Status)
}

// Unreachable wraps a request that got no answer.
type Unreachable struct{ Err error }

func (e *Unreachable) Error() string { return "cannot reach the install: " + e.Err.Error() }
func (e *Unreachable) Unwrap() error { return e.Err }

// IsAuth reports whether err is the install refusing the key itself.
func IsAuth(err error) bool {
	var apiErr *APIError
	return errors.As(err, &apiErr) && apiErr.Status == http.StatusUnauthorized
}

// Do sends a request and returns the answer's body, or an error for a
// status of 400 or more.
func (c *Client) Do(method, path string, body io.Reader, contentType, accept string) ([]byte, error) {
	req, err := http.NewRequest(method, c.BaseURL+path, body)
	if err != nil {
		return nil, err
	}
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	if accept != "" {
		req.Header.Set("Accept", accept)
	}
	if c.Token != "" {
		req.Header.Set("Authorization", "Bearer "+c.Token)
	}
	req.Header.Set("User-Agent", "alternera-cli/"+Version)

	resp, err := c.HTTP.Do(req)
	if err != nil {
		return nil, &Unreachable{Err: err}
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, &Unreachable{Err: err}
	}
	if resp.StatusCode >= 400 {
		return data, &APIError{Status: resp.StatusCode, Message: errorMessage(data, resp.Status)}
	}
	return data, nil
}

// errorMessage reads the install's ways of saying what went wrong:
// {"error": "..."}, {"errors": ["..."]} and JSON:API's
// {"errors": [{"detail": "...", "source": {...}}]}.
func errorMessage(data []byte, status string) string {
	var plain struct {
		Error  any   `json:"error"`
		Errors []any `json:"errors"`
	}
	if json.Unmarshal(data, &plain) != nil {
		if s := strings.TrimSpace(string(data)); s != "" && len(s) < 300 {
			return s
		}
		return status
	}
	if s, ok := plain.Error.(string); ok && s != "" {
		return s
	}
	var lines []string
	for _, e := range plain.Errors {
		switch v := e.(type) {
		case string:
			lines = append(lines, v)
		case map[string]any:
			msg, _ := v["detail"].(string)
			if msg == "" {
				msg, _ = v["title"].(string)
			}
			if src, ok := v["source"].(map[string]any); ok {
				if ptr, ok := src["pointer"].(string); ok && ptr != "" {
					msg = ptr + ": " + msg
				}
			}
			if msg != "" {
				lines = append(lines, msg)
			}
		}
	}
	if len(lines) > 0 {
		return strings.Join(lines, "; ")
	}
	return status
}

// JSON sends `in` as JSON (none when nil) and decodes the answer into `out`
// (ignored when nil).
func (c *Client) JSON(method, path string, in, out any) error {
	var body io.Reader
	ctype := ""
	if in != nil {
		data, err := json.Marshal(in)
		if err != nil {
			return err
		}
		body = bytes.NewReader(data)
		ctype = "application/json"
	}
	data, err := c.Do(method, path, body, ctype, "application/json")
	if err != nil {
		return err
	}
	if out != nil && len(bytes.TrimSpace(data)) > 0 {
		return json.Unmarshal(data, out)
	}
	return nil
}

// Resource is one JSON:API resource object.
type Resource struct {
	ID         string         `json:"id,omitempty"`
	Type       string         `json:"type"`
	Attributes map[string]any `json:"attributes"`
}

type document struct {
	Data json.RawMessage `json:"data"`
	Meta map[string]any  `json:"meta,omitempty"`
}

const jsonAPI = "application/vnd.api+json"

func (c *Client) jsonAPI(method, path string, in any) (document, error) {
	var doc document
	var body io.Reader
	ctype := ""
	if in != nil {
		data, err := json.Marshal(in)
		if err != nil {
			return doc, err
		}
		body = bytes.NewReader(data)
		ctype = jsonAPI
	}
	data, err := c.Do(method, "/api/json"+path, body, ctype, jsonAPI)
	if err != nil {
		return doc, err
	}
	if len(bytes.TrimSpace(data)) == 0 {
		return doc, nil
	}
	err = json.Unmarshal(data, &doc)
	return doc, err
}

// List reads every record of a JSON:API index, page by page, with
// `filter` as filter[key]=value.
func (c *Client) List(path string, filter map[string]string) ([]Resource, error) {
	const limit = 500
	var all []Resource
	for offset := 0; ; offset += limit {
		q := url.Values{}
		for k, v := range filter {
			q.Set("filter["+k+"]", v)
		}
		q.Set("page[limit]", fmt.Sprint(limit))
		q.Set("page[offset]", fmt.Sprint(offset))
		doc, err := c.jsonAPI(http.MethodGet, path+"?"+q.Encode(), nil)
		if err != nil {
			return nil, err
		}
		var page []Resource
		if err := json.Unmarshal(doc.Data, &page); err != nil {
			return nil, err
		}
		all = append(all, page...)
		if len(page) < limit {
			return all, nil
		}
	}
}

// Get reads one record.
func (c *Client) Get(path string) (Resource, error) {
	var r Resource
	doc, err := c.jsonAPI(http.MethodGet, path, nil)
	if err != nil {
		return r, err
	}
	err = json.Unmarshal(doc.Data, &r)
	return r, err
}

// Create posts a record and returns it with the answer's meta.
func (c *Client) Create(path, typ string, attrs map[string]any) (Resource, map[string]any, error) {
	return c.write(http.MethodPost, path, Resource{Type: typ, Attributes: attrs})
}

// Update patches a record and returns it with the answer's meta.
func (c *Client) Update(path, typ, id string, attrs map[string]any) (Resource, map[string]any, error) {
	return c.write(http.MethodPatch, path, Resource{ID: id, Type: typ, Attributes: attrs})
}

func (c *Client) write(method, path string, r Resource) (Resource, map[string]any, error) {
	var out Resource
	if r.Attributes == nil {
		r.Attributes = map[string]any{}
	}
	doc, err := c.jsonAPI(method, path, map[string]any{"data": r})
	if err != nil {
		return out, nil, err
	}
	if len(doc.Data) > 0 {
		err = json.Unmarshal(doc.Data, &out)
	}
	return out, doc.Meta, err
}

// Delete removes a record.
func (c *Client) Delete(path string) error {
	_, err := c.jsonAPI(http.MethodDelete, path, nil)
	return err
}

// PlainJSONAPI sends a generic action route's body ({"data": in}) and
// decodes its plain JSON answer: the pipeline release routes.
func (c *Client) PlainJSONAPI(method, path string, in map[string]any, out any) error {
	var body io.Reader
	ctype := ""
	if in != nil {
		data, err := json.Marshal(map[string]any{"data": in})
		if err != nil {
			return err
		}
		body = bytes.NewReader(data)
		ctype = jsonAPI
	}
	data, err := c.Do(method, "/api/json"+path, body, ctype, jsonAPI)
	if err != nil {
		return err
	}
	if out != nil && len(bytes.TrimSpace(data)) > 0 {
		return json.Unmarshal(data, out)
	}
	return nil
}

// Tool calls one of the install's MCP tools with the API key, as an
// assistant would, and decodes its JSON answer into `out` (ignored when
// nil). Settings with no JSON:API route (auth profiles, trusted issuers,
// stores, triggers, API definition imports and releases, tenant settings)
// are reached this way, through the same checks the tool applies for an
// assistant. `args` nil calls a tool that takes no input; otherwise they
// go as its `input`. No MCP session is opened: a call stands alone, so it
// works through a load balancer, and it acts in the key's tenant (a
// tenant-bound key's, else the key's default).
func (c *Client) Tool(name string, args map[string]any, out any) error {
	arguments := map[string]any{}
	if args != nil {
		arguments["input"] = args
	}
	req := map[string]any{
		"jsonrpc": "2.0", "id": 1, "method": "tools/call",
		"params": map[string]any{"name": name, "arguments": arguments},
	}
	var answer struct {
		Error *struct {
			Message string `json:"message"`
		} `json:"error"`
		Result *struct {
			IsError bool `json:"isError"`
			Content []struct {
				Text string `json:"text"`
			} `json:"content"`
		} `json:"result"`
	}
	if err := c.JSON(http.MethodPost, "/mcp", req, &answer); err != nil {
		return err
	}
	switch {
	case answer.Error != nil:
		return &APIError{Status: http.StatusBadRequest, Message: name + ": " + answer.Error.Message}
	case answer.Result == nil || len(answer.Result.Content) == 0:
		return &APIError{Status: http.StatusBadGateway, Message: name + ": the install answered nothing"}
	}
	text := answer.Result.Content[0].Text
	if answer.Result.IsError {
		return &APIError{Status: http.StatusUnprocessableEntity, Message: name + ": " + text}
	}
	if out == nil {
		return nil
	}
	if err := json.Unmarshal([]byte(text), out); err != nil {
		// A tool that answers in words (a confirmation) rather than JSON.
		if s, ok := out.(*any); ok {
			*s = text
			return nil
		}
		return fmt.Errorf("%s: reading its answer: %w", name, err)
	}
	return nil
}

// Upload posts a file as multipart `file` with `fields` beside it.
func (c *Client) Upload(path, filename string, content []byte, fields map[string]string, out any) error {
	var buf bytes.Buffer
	w := multipart.NewWriter(&buf)
	for k, v := range fields {
		if err := w.WriteField(k, v); err != nil {
			return err
		}
	}
	part, err := w.CreateFormFile("file", filename)
	if err != nil {
		return err
	}
	if _, err := part.Write(content); err != nil {
		return err
	}
	if err := w.Close(); err != nil {
		return err
	}
	data, err := c.Do(http.MethodPost, path, &buf, w.FormDataContentType(), "application/json")
	if out != nil && len(bytes.TrimSpace(data)) > 0 {
		// A refused import still answers with its preview.
		if jerr := json.Unmarshal(data, out); jerr != nil && err == nil {
			return jerr
		}
	}
	return err
}
