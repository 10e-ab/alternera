package cmd

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"io"
	"math/big"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type toolCall struct {
	name  string
	input map[string]any // nil: called with no input
}

// more answers the routes the commands in tools.go, certs.go, apis.go and
// settings.go call: /mcp, and the JSON:API collections they read names in.
func (f *fakeInstall) more(w http.ResponseWriter, r *http.Request) bool {
	base := "/api/json/tenants/" + tenantID
	data := func(v any) { json.NewEncoder(w).Encode(map[string]any{"data": v}) }
	switch {
	case r.URL.Path == "/mcp":
		f.tool(w, r)
	case r.URL.Path == base+"/pipelines":
		data([]map[string]any{{"id": "p1", "type": "pipeline", "attributes": map[string]any{"name": "Nightly"}}})
	case r.URL.Path == base+"/proxy-users":
		data([]map[string]any{{"id": "u1", "type": "proxy_user", "attributes": map[string]any{"display_name": "Pipelines"}}})
	case r.URL.Path == base+"/upstream-ca-certificates" && r.Method == http.MethodGet:
		if f.caCerts == nil {
			data([]map[string]any{})
		} else {
			data(f.caCerts)
		}
	case strings.HasPrefix(r.URL.Path, base+"/upstream-ca-certificates/") && r.Method == http.MethodPatch:
		var doc struct {
			Data map[string]any `json:"data"`
		}
		json.NewDecoder(r.Body).Decode(&doc)
		f.writes = append(f.writes, doc.Data)
		json.NewEncoder(w).Encode(doc)
	case r.URL.Path == base+"/upstream-ca-certificates" && r.Method == http.MethodPost:
		var doc struct {
			Data map[string]any `json:"data"`
		}
		json.NewDecoder(r.Body).Decode(&doc)
		f.writes = append(f.writes, doc.Data)
		doc.Data["id"] = "c1"
		w.WriteHeader(201)
		json.NewEncoder(w).Encode(doc)
	case r.URL.Path == base+"/server-certificates":
		data([]map[string]any{{"id": "sc1", "type": "server_certificate", "attributes": map[string]any{"name": "Shop"}}})
	case r.URL.Path == base+"/reverse-sites/s1" && r.Method == http.MethodPatch:
		var doc struct {
			Data map[string]any `json:"data"`
		}
		json.NewDecoder(r.Body).Decode(&doc)
		f.writes = append(f.writes, doc.Data)
		json.NewEncoder(w).Encode(doc)
	case r.URL.Path == "/api/admin/users":
		data([]map[string]any{{"id": "a1", "email": "ops@example.com", "name": "Ops", "super_admin": false, "disabled": false}})
	default:
		return false
	}
	return true
}

func (f *fakeInstall) tool(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Params struct {
			Name      string `json:"name"`
			Arguments struct {
				Input map[string]any `json:"input"`
			} `json:"arguments"`
		} `json:"params"`
	}
	body, _ := io.ReadAll(r.Body)
	json.Unmarshal(body, &req)
	name, in := req.Params.Name, req.Params.Arguments.Input
	f.calls = append(f.calls, toolCall{name, in})

	answer := func(v any) {
		text, _ := json.Marshal(v)
		json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": 1, "result": map[string]any{
			"isError": false, "content": []any{map[string]any{"type": "text", "text": string(text)}}}})
	}
	switch name {
	case "get_current_tenant":
		id := f.keyTenant
		if id == "" {
			id = tenantID
		}
		answer(map[string]any{"tenant_id": id, "tenant_name": "Bound"})
	case "list_auth_profiles":
		answer(map[string]any{"count": len(f.auth), "auth_profiles": f.auth})
	case "list_pipeline_triggers":
		answer(map[string]any{"triggers": []any{map[string]any{"id": "t1", "name": "nightly", "mode": "cron"}}})
	case "list_stores":
		answer(map[string]any{"stores": []any{map[string]any{"name": "seen", "config": map[string]any{"kind": "persistent"}, "stats": map[string]any{"entries": 3}}}})
	case "get_tenant_settings":
		answer(map[string]any{"id": tenantID, "protocol": map[string]any{"ssl_verification_mode": "verify_peer"}, "masking": map[string]any{}})
	case "get_api_definition":
		answer(map[string]any{"name": in["name"], "hosts": []any{"old.example.com"}})
	case "create_auth_profile":
		json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": 1, "result": map[string]any{
			"isError": true, "content": []any{map[string]any{"type": "text", "text": "Failed to create auth profile: name taken"}}}})
	default:
		answer(map[string]any{"ok": true})
	}
}

func (f *fakeInstall) called(name string) []toolCall {
	var out []toolCall
	for _, c := range f.calls {
		if c.name == name {
			out = append(out, c)
		}
	}
	return out
}

func writeFile(t *testing.T, name, content string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestToolCommandsListThroughMCP(t *testing.T) {
	f, run := setup(t)
	code, out, errOut := run("stores", "list")
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	// A store's settings and counts are flattened into its row.
	if !strings.Contains(out, "seen") || !strings.Contains(out, "persistent") || !strings.Contains(out, "3") {
		t.Fatalf("output:\n%s", out)
	}
	if got := f.called("list_stores"); len(got) != 1 || got[0].input != nil {
		t.Fatalf("a tool with no input is called with none: %+v", got)
	}
}

func TestToolCommandsRefuseAKeyBoundToAnotherTenant(t *testing.T) {
	f, run := setup(t)
	f.keyTenant = "99999999-2222-3333-4444-555555555555"
	code, _, errOut := run("triggers", "list")
	if code != exitUsage || !strings.Contains(errOut, `acts in tenant "Bound"`) {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	if len(f.called("list_pipeline_triggers")) != 0 {
		t.Fatal("nothing may be read in the other tenant")
	}
}

func TestSaveCreatesThenUpdatesByName(t *testing.T) {
	f, run := setup(t)
	file := writeFile(t, "p.yaml", "name: Carrier\ngrant_type: static_token\n")

	// The install refuses the create: its words come through.
	code, _, errOut := run("auth-profiles", "save", "-f", file)
	if code != exitRefused || !strings.Contains(errOut, "name taken") {
		t.Fatalf("exit %d: %s", code, errOut)
	}

	f.auth = []map[string]any{{"id": "ap1", "name": "Carrier"}}
	code, _, errOut = run("auth-profiles", "save", "-f", file)
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	up := f.called("update_auth_profile")
	if len(up) != 1 || up[0].input["auth_profile_id"] != "ap1" || up[0].input["grant_type"] != "static_token" {
		t.Fatalf("update: %+v", up)
	}
}

func TestTriggerFilesNameThePipelineAndProxyUser(t *testing.T) {
	f, run := setup(t)
	file := writeFile(t, "t.yaml", "name: nightly\npipeline: Nightly\nproxy_user: Pipelines\ncron: 0 2 * * *\n")
	code, _, errOut := run("triggers", "save", "-f", file)
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	saved := f.called("save_pipeline_trigger")
	if len(saved) != 1 {
		t.Fatalf("calls: %+v", f.calls)
	}
	in := saved[0].input
	if in["trigger_id"] != "t1" || in["pipeline_id"] != "p1" || in["proxy_user_id"] != "u1" || in["pipeline"] != nil {
		t.Fatalf("input: %+v", in)
	}
}

func TestSettingsSetCallsTheGroupsTool(t *testing.T) {
	f, run := setup(t)
	file := writeFile(t, "s.yaml", "ssl_verification_mode: verify_peer_custom_ca\n")
	code, _, errOut := run("settings", "set", "rate-limits", "-f", file)
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	if got := f.called("update_tenant_rate_limits"); len(got) != 1 {
		t.Fatalf("calls: %+v", f.calls)
	}
	code, _, errOut = run("settings", "get", "nope")
	if code != exitUsage || !strings.Contains(errOut, "masking, protocol") {
		t.Fatalf("exit %d: %s", code, errOut)
	}
}

func TestAPIImportSetsTheHostsOfAnExistingDefinition(t *testing.T) {
	f, run := setup(t)
	spec := writeFile(t, "api.yaml", "openapi: 3.1.0\n")
	code, _, errOut := run("apis", "import", "Orders", "-f", spec, "--host", "api.example.com", "--namespace", "orders")
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	imp := f.called("import_api_definition")
	if len(imp) != 1 || imp[0].input["text"] != "openapi: 3.1.0\n" || imp[0].input["namespace"] != "orders" {
		t.Fatalf("import: %+v", imp)
	}
	saved := f.called("save_api_definition")
	if len(saved) != 1 || saved[0].input["name"] != "Orders" {
		t.Fatalf("the hosts differed, so they are saved: %+v", f.calls)
	}
}

// testCA writes a self-signed CA certificate and answers its path and DER.
func testCA(t *testing.T) (string, []byte) {
	t.Helper()
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(0xABC), Subject: pkix.Name{CommonName: "Test CA", Organization: []string{"Acme"}},
		NotBefore: time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC), NotAfter: time.Date(2036, 1, 1, 0, 0, 0, 0, time.UTC),
		IsCA: true, BasicConstraintsValid: true,
	}
	der, _ := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	return writeFile(t, "ca.crt", string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))), der
}

func TestCACertificateFieldsComeFromItsPEM(t *testing.T) {
	f, run := setup(t)
	pemFile, _ := testCA(t)
	attrs := writeFile(t, "ca.yaml", "name: Test CA\n")

	code, _, errOut := run("ca-certs", "save", "-f", attrs, "--file-value", "cert_pem="+pemFile)
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	if len(f.writes) != 1 {
		t.Fatalf("writes: %+v", f.writes)
	}
	got := f.writes[0]["attributes"].(map[string]any)
	want := map[string]any{
		"subject": "CN=Test CA,O=Acme", "issuer": "CN=Test CA,O=Acme", "serial_number": "ABC",
		"valid_from": "2026-01-01T00:00:00Z", "valid_until": "2036-01-01T00:00:00Z",
		"key_type": "EC", "key_size": float64(256), "tenant_id": tenantID,
	}
	for k, v := range want {
		if got[k] != v {
			t.Fatalf("%s = %v, want %v (all: %v)", k, got[k], v, got)
		}
	}
	if fp, _ := got["fingerprint_sha256"].(string); len(fp) != 64 {
		t.Fatalf("fingerprint: %q", fp)
	}
}

func TestEveryKindHasListAndGet(t *testing.T) {
	_, run := setup(t)
	a := &app{}
	root := a.rootCommand()
	for _, c := range root.Commands() {
		subs := map[string]bool{}
		for _, s := range c.Commands() {
			subs[s.Name()] = true
		}
		if len(subs) == 0 || c.Name() == "help" || c.Name() == "completion" {
			continue
		}
		if !subs["list"] || !(subs["get"] || subs["show"]) {
			t.Errorf("%s has no list and get: %v", c.Name(), subs)
		}
	}
	code, out, errOut := run("users", "get", "OPS@example.com")
	if code != 0 || !strings.Contains(out, "name: Ops") {
		t.Fatalf("exit %d: %s%s", code, out, errOut)
	}
}

func TestSiteFileNamesItsCertificateAndTakesSecretsFromTheEnvironment(t *testing.T) {
	f, run := setup(t)
	t.Setenv("SITE_NOTE", "from the environment")
	file := writeFile(t, "site.yaml", "name: api\nserver_certificate: Shop\n")
	code, _, errOut := run("sites", "save", "-f", file, "--env-value", "description=SITE_NOTE")
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	got := f.writes[0]["attributes"].(map[string]any)
	if got["server_certificate_id"] != "sc1" || got["server_certificate"] != nil || got["description"] != "from the environment" {
		t.Fatalf("attributes: %v", got)
	}
	code, _, errOut = run("sites", "save", "-f", file, "--env-value", "description=NOT_SET_ANYWHERE")
	if code != exitUsage || !strings.Contains(errOut, "NOT_SET_ANYWHERE is not set") {
		t.Fatalf("exit %d: %s", code, errOut)
	}
}

func TestStoreSettingsSaveBeforeAnythingWritesTheStore(t *testing.T) {
	f, run := setup(t)
	file := writeFile(t, "store.yaml", "name: outbox\nkind: persistent\ndefault_ttl_seconds: 0\n")
	code, _, errOut := run("stores", "save", "-f", file)
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	got := f.called("update_store_config")
	if len(got) != 1 || got[0].input["store"] != "outbox" || got[0].input["name"] != nil || got[0].input["kind"] != "persistent" {
		t.Fatalf("calls: %+v", got)
	}
	// Named in the message, though the name went to the tool as `store`.
	if !strings.Contains(errOut, " store outbox") {
		t.Fatalf("message: %s", errOut)
	}
}

func TestReleaseCreateActivatesWhatItMade(t *testing.T) {
	f, run := setup(t)
	code, out, errOut := run("releases", "create", "--name", "Built", "--activate", "-o", "json")
	if code != 0 || !strings.Contains(errOut, "activated release 2.1") {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	// It prints the release as activated, not as it was created.
	if !strings.Contains(out, `"state": "active"`) {
		t.Fatalf("printed: %s", out)
	}
	want := "POST /api/json/tenants/" + tenantID + "/pipeline-releases/r7/activate"
	for _, req := range f.requests {
		if req == want {
			return
		}
	}
	t.Fatalf("no %s in %v", want, f.requests)
}

func TestSavingACertificateAgainKeepsItAndSaysWhenTheFileHoldsAnother(t *testing.T) {
	f, run := setup(t)
	pemFile, der := testCA(t)
	sum := sha256.Sum256(der)
	attrs := writeFile(t, "ca.yaml", "name: Test CA\ndescription: world\n")
	save := func() (int, string) {
		f.writes = nil
		code, _, errOut := run("ca-certs", "save", "-f", attrs, "--file-value", "cert_pem="+pemFile)
		return code, errOut
	}

	// The same certificate: its description changes, the PEM is left out.
	f.caCerts = []map[string]any{{"id": "c9", "type": "upstream_ca_certificate", "attributes": map[string]any{
		"name": "Test CA", "fingerprint_sha256": strings.ToUpper(hex.EncodeToString(sum[:]))}}}
	code, errOut := save()
	if code != 0 || strings.Contains(errOut, "warning") {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	got := f.writes[0]["attributes"].(map[string]any)
	if got["description"] != "world" || got["cert_pem"] != nil || got["subject"] != nil {
		t.Fatalf("attributes: %v", got)
	}

	// Another certificate than the one kept: said, and still left out.
	f.caCerts[0]["attributes"].(map[string]any)["fingerprint_sha256"] = "00ff"
	code, errOut = save()
	if code != 0 || !strings.Contains(errOut, "keeps the certificate it was made with") {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	if f.writes[0]["attributes"].(map[string]any)["cert_pem"] != nil {
		t.Fatal("a certificate is fixed once made")
	}
}

func TestReleaseCreateNamesTheReleaseWhenActivationFails(t *testing.T) {
	f, run := setup(t)
	f.refuseActivate = true
	code, _, errOut := run("releases", "create", "--activate")
	if code != exitRefused || !strings.Contains(errOut, "created release 2.1 but could not activate it") {
		t.Fatalf("exit %d: %s", code, errOut)
	}
}

func TestResourceNounReadsAsWords(t *testing.T) {
	r := resource{typ: "upstream_ca_certificate"}
	if got := r.noun(); got != "upstream CA certificate" {
		t.Fatalf("noun = %q", got)
	}
}
