package cmd

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

const tenantID = "11111111-2222-3333-4444-555555555555"

// fakeInstall answers the routes the CLI calls and records uploads.
type fakeInstall struct {
	mu       sync.Mutex
	uploads  []upload
	requests []string
	preview  map[string]any
	members  []map[string]any
	status   int    // forced status for every request, when set
	body     string // the forced answer's body, when set

	// MCP tool calls (tools_test.go): what was called, and the tenant the
	// key acts in (tenantID when empty).
	calls     []toolCall
	keyTenant string
	writes    []map[string]any // JSON:API writes, by their data
	auth      []map[string]any // the auth profiles the fake keeps
	caCerts   []map[string]any // the CA certificates the fake keeps
	// refuseActivate: a release's activation answers 422.
	refuseActivate bool
}

type upload struct {
	path    string
	fields  map[string]string
	entries map[string]string
}

func (f *fakeInstall) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.requests = append(f.requests, r.Method+" "+r.URL.Path)
	if f.status != 0 {
		w.WriteHeader(f.status)
		if f.body == "" {
			f.body = `{"error":"forced"}`
		}
		w.Write([]byte(f.body))
		return
	}
	data := func(v any) { json.NewEncoder(w).Encode(map[string]any{"data": v}) }
	switch {
	case r.URL.Path == "/api/json/tenants":
		data([]map[string]any{{"id": tenantID, "type": "tenant", "attributes": map[string]any{"name": "Acme", "slug": "acme"}}})
	case r.URL.Path == "/api/json/tenants/"+tenantID:
		data(map[string]any{"id": tenantID, "type": "tenant", "attributes": map[string]any{"name": "Acme", "slug": "acme"}})
	case r.URL.Path == "/api/json/tenants/"+tenantID+"/basic" && r.Method == http.MethodPatch:
		var doc struct {
			Data map[string]any `json:"data"`
		}
		json.NewDecoder(r.Body).Decode(&doc)
		f.writes = append(f.writes, doc.Data)
		json.NewEncoder(w).Encode(doc)
	case r.URL.Path == "/api/admin/api-keys" && r.Method == http.MethodGet:
		data([]map[string]any{
			{"id": "k1", "name": "console", "role": "super_admin", "tenant_id": nil},
			{"id": "k2", "name": "cli", "role": "tenant_admin", "tenant_id": tenantID},
			{"id": "k3", "name": "cli", "role": "tenant_admin", "tenant_id": tenantID}})
	case r.URL.Path == "/api/admin/api-keys" && r.Method == http.MethodPost:
		var body map[string]any
		json.NewDecoder(r.Body).Decode(&body)
		f.writes = append(f.writes, body)
		w.WriteHeader(201)
		data(map[string]any{"api_key": "new-key", "role": "tenant_admin", "tenant_id": tenantID,
			"expires_at": "2027-01-01T00:00:00Z", "email": "admin@example.com"})
	case r.URL.Path == "/api/json/tenants/"+tenantID+"/reverse-sites":
		data([]map[string]any{{"id": "s1", "type": "reverse_site", "attributes": map[string]any{"name": "api", "hostnames": []string{"api.example.com"}, "enabled": true}}})
	case r.URL.Path == "/api/json/tenants/"+tenantID+"/environments":
		data([]map[string]any{{"id": "e1", "type": "environment", "attributes": map[string]any{"name": "staging"}}})
	case r.URL.Path == "/api/json/tenants/"+tenantID+"/variables":
		data([]map[string]any{{"id": "v1", "type": "variable", "attributes": map[string]any{
			"key": "TOKEN", "environment_id": "e1", "is_global": false, "is_secret": true,
			"display_value": "••••", "description": "kept"}}})
	case r.URL.Path == "/api/tenants/"+tenantID+"/export":
		// The :tenant_api pipeline negotiates JSON only, as the install's does.
		if r.Header.Get("Accept") == "application/zip" {
			w.WriteHeader(406)
			return
		}
		w.Header().Set("Content-Type", "application/zip")
		w.Write([]byte("PK-zip"))
	case r.URL.Path == "/api/json/tenants/"+tenantID+"/pipeline-releases" && r.Method == http.MethodPost:
		json.NewEncoder(w).Encode(map[string]any{"id": "r7", "number": 7, "version": "2.1"})
	case r.URL.Path == "/api/json/tenants/"+tenantID+"/pipeline-releases":
		json.NewEncoder(w).Encode(map[string]any{"releases": []map[string]any{
			{"id": "r3", "number": 3, "version": "1.2"},
			{"id": "r5", "number": 5, "version": "3"},
			{"id": "r6", "number": 6, "version": "2.0"},
		}})
	case f.refuseActivate && strings.HasSuffix(r.URL.Path, "/activate"):
		w.WriteHeader(422)
		w.Write([]byte(`{"error":"release control is off"}`))
	case strings.HasSuffix(r.URL.Path, "/activate"):
		json.NewEncoder(w).Encode(map[string]any{"id": "r7", "number": 7, "version": "2.1", "state": "active"})
	case strings.HasPrefix(r.URL.Path, "/api/json/tenants/"+tenantID+"/pipeline-releases/"):
		json.NewEncoder(w).Encode(map[string]any{"id": strings.TrimPrefix(r.URL.Path, "/api/json/tenants/"+tenantID+"/pipeline-releases/")})
	case r.URL.Path == "/api/tenants/"+tenantID+"/members":
		data(f.members)
	case strings.HasPrefix(r.URL.Path, "/api/tenants/"+tenantID+"/import/"):
		f.uploads = append(f.uploads, readUpload(r))
		if strings.HasSuffix(r.URL.Path, "/validate") {
			if f.preview["valid"] == false {
				w.WriteHeader(422)
			}
			data(f.preview)
		} else {
			data(map[string]any{"results": map[string]any{"tenant_variables": map[string]any{"created": 0, "updated": 1, "failed": 0, "errors": []any{}}}, "errors": []any{}})
		}
	default:
		if f.more(w, r) {
			return
		}
		w.WriteHeader(404)
		w.Write([]byte(`{"error":"no route ` + r.URL.Path + `"}`))
	}
}

func readUpload(r *http.Request) upload {
	u := upload{path: r.URL.Path, fields: map[string]string{}, entries: map[string]string{}}
	r.ParseMultipartForm(10 << 20)
	for k, v := range r.MultipartForm.Value {
		u.fields[k] = v[0]
	}
	f, _, err := r.FormFile("file")
	if err != nil {
		return u
	}
	b, _ := io.ReadAll(f)
	zr, err := zip.NewReader(bytes.NewReader(b), int64(len(b)))
	if err != nil {
		return u
	}
	for _, e := range zr.File {
		rc, _ := e.Open()
		c, _ := io.ReadAll(rc)
		rc.Close()
		u.entries[e.Name] = string(c)
	}
	return u
}

func setup(t *testing.T) (*fakeInstall, func(args ...string) (int, string, string)) {
	t.Helper()
	f := &fakeInstall{preview: map[string]any{
		"valid": true, "errors": []any{}, "warnings": []any{},
		"summary": map[string]any{"tenant_variables": map[string]any{"create": 0, "update": 1, "skip": 0}},
		"changes": []any{map[string]any{"action": "update", "resource_type": "variable", "name": "staging/TOKEN"}},
		"secrets": []any{},
	}}
	srv := httptest.NewServer(f)
	t.Cleanup(srv.Close)
	t.Setenv("ALTERNERA_CONFIG", filepath.Join(t.TempDir(), "config.yaml"))
	t.Setenv("ALTERNERA_URL", srv.URL)
	t.Setenv("ALTERNERA_TOKEN", "k")
	t.Setenv("ALTERNERA_TENANT", "acme")
	return f, func(args ...string) (int, string, string) {
		var out, errb bytes.Buffer
		code := run(args, &out, &errb, strings.NewReader(""))
		return code, out.String(), errb.String()
	}
}

func TestSitesListResolvesTheTenantBySlug(t *testing.T) {
	_, run := setup(t)
	code, out, errOut := run("sites", "list")
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	if !strings.Contains(out, "api.example.com") || !strings.Contains(out, "NAME") {
		t.Fatalf("output:\n%s", out)
	}
	code, out, _ = run("sites", "get", "api", "-o", "json")
	if code != 0 || !strings.Contains(out, `"id": "s1"`) {
		t.Fatalf("exit %d:\n%s", code, out)
	}
}

func TestVarsListNamesTheEnvironment(t *testing.T) {
	_, run := setup(t)
	code, out, errOut := run("vars", "list", "--env", "staging")
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	if !strings.Contains(out, "TOKEN") || !strings.Contains(out, "staging") {
		t.Fatalf("output:\n%s", out)
	}
}

func TestVarsSetSendsASecretOutsideTheArchive(t *testing.T) {
	f, run := setup(t)
	valueFile := filepath.Join(t.TempDir(), "v")
	os.WriteFile(valueFile, []byte("s3cret\n"), 0o600)

	code, _, errOut := run("vars", "set", "TOKEN", "--env", "staging", "--secret", "--from-file", valueFile)
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	if len(f.uploads) != 2 || !strings.HasSuffix(f.uploads[1].path, "/apply") {
		t.Fatalf("uploads: %+v", f.uploads)
	}
	up := f.uploads[1]
	doc := up.entries["variables/staging__TOKEN.yaml"]
	if doc == "" || strings.Contains(doc, "s3cret") {
		t.Fatalf("the archive must name the variable and not carry its value:\n%s", doc)
	}
	if !strings.Contains(doc, "description: kept") {
		t.Fatalf("the stored description was not kept:\n%s", doc)
	}
	if up.fields["secrets"] != `{"staging/TOKEN":"s3cret"}` {
		t.Fatalf("secrets field: %q", up.fields["secrets"])
	}
	if up.fields["import_mode"] != "update_existing" || up.fields["include_tests"] != "false" || up.fields["include_variables"] != "true" {
		t.Fatalf("fields: %v", up.fields)
	}
}

func TestVarsSetKeepsAStoredSecretSecret(t *testing.T) {
	f, run := setup(t)
	valueFile := filepath.Join(t.TempDir(), "v")
	os.WriteFile(valueFile, []byte("rotated\n"), 0o600)

	code, _, errOut := run("vars", "set", "TOKEN", "--env", "staging", "--from-file", valueFile)
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	up := f.uploads[len(f.uploads)-1]
	if doc := up.entries["variables/staging__TOKEN.yaml"]; !strings.Contains(doc, "secret: true") || strings.Contains(doc, "rotated") {
		t.Fatalf("the stored secret must stay a secret:\n%s", doc)
	}
	if up.fields["secrets"] != `{"staging/TOKEN":"rotated"}` {
		t.Fatalf("secrets field: %q", up.fields["secrets"])
	}
}

func TestImportStopsOnAnInvalidPreview(t *testing.T) {
	f, run := setup(t)
	f.preview["valid"] = false
	f.preview["errors"] = []any{"pipelines/x.yaml: bad"}
	file := filepath.Join(t.TempDir(), "a.zip")
	os.WriteFile(file, []byte("zip"), 0o600)

	code, _, errOut := run("import", file, "--yes")
	if code != exitRefused {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	if !strings.Contains(errOut, "pipelines/x.yaml: bad") {
		t.Fatalf("stderr:\n%s", errOut)
	}
	for _, u := range f.uploads {
		if strings.HasSuffix(u.path, "/apply") {
			t.Fatal("applied an invalid archive")
		}
	}
}

func TestImportWithoutATerminalNeedsYes(t *testing.T) {
	f, run := setup(t)
	file := filepath.Join(t.TempDir(), "a.zip")
	os.WriteFile(file, []byte("zip"), 0o600)
	code, _, errOut := run("import", file)
	if code != exitUsage || !strings.Contains(errOut, "--yes") {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	if len(f.uploads) != 1 {
		t.Fatalf("want only the validation, got %d uploads", len(f.uploads))
	}
}

func TestApplyDryRunShowsThePlanAndWritesNothing(t *testing.T) {
	f, run := setup(t)
	f.members = []map[string]any{{"email": "ops@example.com", "role": "log_viewer"}}
	dir := t.TempDir()
	spec := filepath.Join(dir, "apply.yaml")
	os.WriteFile(spec, []byte(`
tenants:
  - name: Acme
    members:
      - {email: ops@example.com, role: tenant_admin}
    environments:
      - name: staging
        variables:
          - {key: TOKEN, secret: true, from_env: TEST_TOKEN}
  - name: Newco
    variables:
      - {key: REGION, value: eu}
`), 0o600)
	t.Setenv("TEST_TOKEN", "t0k")

	code, out, errOut := run("apply", "-f", spec, "--dry-run")
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	for _, want := range []string{
		"tenant Acme:", "member   ops@example.com → tenant_admin", "update   variable staging/TOKEN",
		"tenant Newco: create", "create   variable REGION",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("missing %q in:\n%s", want, out)
		}
	}
	for _, r := range f.requests {
		if strings.HasPrefix(r, "PUT ") || strings.HasSuffix(r, "/apply") || strings.HasPrefix(r, "POST /api/admin") {
			t.Errorf("a dry run wrote: %s", r)
		}
	}
	if f.uploads[0].fields["secrets"] != `{"staging/TOKEN":"t0k"}` {
		t.Errorf("secrets: %q", f.uploads[0].fields["secrets"])
	}
}

func TestApplyRefusesASecretWithNothingToKeep(t *testing.T) {
	f, run := setup(t)
	spec := filepath.Join(t.TempDir(), "apply.yaml")

	// A new tenant stores nothing.
	os.WriteFile(spec, []byte("tenants:\n  - name: Newco\n    variables:\n      - {key: TOKEN, secret: true}\n"), 0o600)
	code, _, errOut := run("apply", "-f", spec, "--dry-run")
	if code != exitUsage || !strings.Contains(errOut, "secret TOKEN needs a value") {
		t.Fatalf("new tenant: exit %d: %s", code, errOut)
	}

	// An existing tenant that stores none.
	f.preview["secrets"] = []any{map[string]any{"name": "TOKEN", "stored": false, "supplied": false}}
	os.WriteFile(spec, []byte("tenants:\n  - name: Acme\n    variables:\n      - {key: TOKEN, secret: true}\n"), 0o600)
	code, _, errOut = run("apply", "-f", spec, "--dry-run")
	if code != exitUsage || !strings.Contains(errOut, "the tenant stores none") {
		t.Fatalf("existing tenant: exit %d: %s", code, errOut)
	}

	// One it stores is kept.
	f.preview["secrets"] = []any{map[string]any{"name": "TOKEN", "stored": true, "supplied": false}}
	if code, _, errOut = run("apply", "-f", spec, "--dry-run"); code != 0 {
		t.Fatalf("stored secret: exit %d: %s", code, errOut)
	}
}

func TestApplyRefusesUnknownFields(t *testing.T) {
	_, run := setup(t)
	spec := filepath.Join(t.TempDir(), "apply.yaml")
	os.WriteFile(spec, []byte("tenants:\n  - name: Acme\n    sites: []\n"), 0o600)
	code, _, errOut := run("apply", "-f", spec, "--dry-run")
	if code != exitUsage || !strings.Contains(errOut, "sites") {
		t.Fatalf("exit %d: %s", code, errOut)
	}
}

func TestExitCodes(t *testing.T) {
	f, run := setup(t)
	if code, _, _ := run("no-such-command"); code != exitUsage {
		t.Errorf("unknown command: exit %d", code)
	}
	// A misspelt subcommand of a group is as wrong as a misspelt command.
	for _, group := range []string{"tenants", "vars", "settings", "stores"} {
		if code, _, errOut := run(group, "frobnicate"); code != exitUsage || !strings.Contains(errOut, "frobnicate") {
			t.Errorf("%s frobnicate: exit %d: %s", group, code, errOut)
		}
	}
	// Called bare, a group still shows its help.
	if code, out, _ := run("tenants"); code != exitOK || !strings.Contains(out, "Available Commands") {
		t.Errorf("tenants: exit %d: %s", code, out)
	}
	f.status = 401
	code, _, errOut := run("sites", "list")
	if code != exitUnreachable || !strings.Contains(errOut, "alternera login") {
		t.Errorf("401: exit %d: %s", code, errOut)
	}
	f.status = 403
	if code, _, _ := run("sites", "list"); code != exitRefused {
		t.Errorf("403: exit %d", code)
	}
	t.Setenv("ALTERNERA_URL", "http://127.0.0.1:1")
	if code, _, _ := run("sites", "list"); code != exitUnreachable {
		t.Errorf("unreachable: exit %d", code)
	}
}

func TestLoginRefusedIsNotAnUnreachableInstall(t *testing.T) {
	f, run := setup(t)
	if code, _, errOut := run("context", "add", "local", "--url", os.Getenv("ALTERNERA_URL")); code != 0 {
		t.Fatalf("context add: exit %d: %s", code, errOut)
	}
	t.Setenv("ALTERNERA_PASSWORD", "wrong")
	f.status = 401
	code, _, errOut := run("login", "--email", "a@example.com")
	if code != exitRefused || !strings.Contains(errOut, "sign-in refused") || strings.Contains(errOut, "hint:") {
		t.Fatalf("exit %d: %s", code, errOut)
	}
}

func TestUsageIsTypedNotGuessedFromText(t *testing.T) {
	f, run := setup(t)
	if code, _, _ := run("sites", "get"); code != exitUsage {
		t.Errorf("missing argument: exit %d", code)
	}
	if code, _, _ := run("sites", "list", "--no-such-flag"); code != exitUsage {
		t.Errorf("unknown flag: exit %d", code)
	}
	// An install's refusal whose words look like cobra's stays a refusal.
	f.status = 422
	f.body = `{"error":"accepts 1 arg(s), received 2"}`
	if code, _, _ := run("sites", "list"); code != exitRefused {
		t.Errorf("422: exit %d", code)
	}
}

func TestPromptsShareOneReader(t *testing.T) {
	a := &app{stderr: io.Discard, stdin: strings.NewReader("one\ntwo\n")}
	first, _ := a.prompt("first")
	second, err := a.prompt("second")
	if first != "one" || second != "two" || err != nil {
		t.Fatalf("got %q, %q, %v", first, second, err)
	}
}

func TestReleaseReferencesThatNameTwoAreRefused(t *testing.T) {
	_, run := setup(t)
	for ref, want := range map[string]string{"2.0": "r6", "#3": "r3", "6": "r6"} {
		code, out, errOut := run("releases", "get", ref, "-o", "json")
		if code != 0 || !strings.Contains(out, `"`+want+`"`) {
			t.Errorf("%s: exit %d: %s%s", ref, code, out, errOut)
		}
	}
	// Version "3" of #5, and #3.
	code, _, errOut := run("releases", "get", "3")
	if code != exitUsage || !strings.Contains(errOut, "give #N or the id") {
		t.Errorf("ambiguous: exit %d: %s", code, errOut)
	}
}

func TestExportWritesTheArchive(t *testing.T) {
	_, run := setup(t)
	out := filepath.Join(t.TempDir(), "a.zip")
	code, _, errOut := run("export", "-O", out)
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	if data, _ := os.ReadFile(out); string(data) != "PK-zip" {
		t.Fatalf("wrote %q", data)
	}
}

func TestApiKeysCreateMakesAKeyForTheTenantAndCanUseIt(t *testing.T) {
	f, run := setup(t)
	code, out, errOut := run("api-keys", "create", "--for-tenant", "Acme", "--name", "setup", "-o", "json")
	if code != 0 || !strings.Contains(out, `"api_key": "new-key"`) {
		t.Fatalf("exit %d: %s%s", code, out, errOut)
	}
	if got := f.writes[0]; got["tenant"] != "Acme" || got["name"] != "setup" || got["expires_in_days"] != float64(90) {
		t.Fatalf("body: %v", got)
	}

	// --use refuses to keep the key in a context for another install than
	// the one ALTERNERA_URL sent the request to.
	if code, _, errOut := run("context", "add", "other", "--url", "http://x"); code != 0 {
		t.Fatalf("context add: %s", errOut)
	}
	writes := len(f.writes)
	if code, _, errOut := run("api-keys", "create", "--use"); code != exitUsage ||
		!strings.Contains(errOut, "wrong install") || len(f.writes) != writes {
		t.Fatalf("exit %d: %s", code, errOut)
	}

	// --use stores it in the context, as login does.
	if code, _, errOut := run("context", "add", "test", "--url", os.Getenv("ALTERNERA_URL")); code != 0 {
		t.Fatalf("context add: %s", errOut)
	}
	code, out, errOut = run("api-keys", "create", "--use")
	if code != 0 || strings.Contains(out, "new-key") {
		t.Fatalf("exit %d: %s%s", code, out, errOut)
	}
	cfg, _ := os.ReadFile(os.Getenv("ALTERNERA_CONFIG"))
	if !strings.Contains(string(cfg), "new-key") || !strings.Contains(string(cfg), tenantID) {
		t.Fatalf("config:\n%s", cfg)
	}
}

func TestTenantsUpdateSendsOnlyWhatChanges(t *testing.T) {
	f, run := setup(t)
	code, _, errOut := run("tenants", "update", "Acme", "--slug", "acme", "--name", "Acme Inc", "--yes")
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	if got := f.writes[0]["attributes"].(map[string]any); got["name"] != "Acme Inc" || got["slug"] != nil {
		t.Fatalf("attributes: %v", got)
	}

	f.writes = nil
	code, _, errOut = run("tenants", "update", "acme", "--slug", "acme")
	if code != 0 || !strings.Contains(errOut, "nothing to change") || f.writes != nil {
		t.Fatalf("exit %d: %s %v", code, errOut, f.writes)
	}

	if code, _, _ := run("tenants", "update", "acme"); code == 0 {
		t.Fatal("an update with nothing to set is a usage error")
	}
}

func TestApiKeysListAndGetByNameOrId(t *testing.T) {
	_, run := setup(t)
	code, out, errOut := run("api-keys", "list")
	if code != 0 || !strings.Contains(out, "console") || !strings.Contains(out, "EXPIRES_AT") {
		t.Fatalf("exit %d: %s%s", code, out, errOut)
	}
	if code, out, _ := run("api-keys", "get", "console"); code != 0 || !strings.Contains(out, "k1") {
		t.Fatalf("exit %d: %s", code, out)
	}
	if code, _, errOut := run("api-keys", "get", "cli"); code == 0 || !strings.Contains(errOut, "give its id") {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	if code, out, _ := run("api-keys", "get", "k3"); code != 0 || !strings.Contains(out, "k3") {
		t.Fatalf("exit %d: %s", code, out)
	}
}
