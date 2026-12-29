package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestMergePolicyHuJSON(t *testing.T) {
	base := []byte(`{
		// personal groups live in OpenBao
		"groups": {
			"group:friends": ["alice@example.com", "bob@example.com",],
		},
		"tagOwners": {
			"tag:server": ["autogroup:admin"],
		},
		"grants": [
			{"src": ["autogroup:admin"], "dst": ["*"], "ip": ["*"]},
		],
		"nodeAttrs": [
			{"target": ["autogroup:member"], "attr": ["funnel"]},
		],
		"tests": [
			{"src": "alice@example.com", "accept": ["tag:media:443"]},
		],
	}`)

	frag := PolicyFragment{
		TagOwners: map[string][]string{
			"tag:server":     {"tag:ci", "autogroup:admin"},
			"tag:monitoring": {"autogroup:admin"},
		},
		Grants: []map[string]any{
			{"src": []any{"autogroup:admin"}, "dst": []any{"*"}, "ip": []any{"*"}}, // duplicate of base
			{"src": []any{"tag:monitoring"}, "dst": []any{"tag:server"}, "ip": []any{"tcp:9100"}},
		},
		AutoApprovers: &AutoApprovers{
			Services: map[string][]string{
				"svc:grafana": {"tag:monitoring"},
			},
		},
	}

	merged, err := MergePolicy(base, frag)
	if err != nil {
		t.Fatalf("MergePolicy failed: %v", err)
	}

	// Unknown top-level field (nodeAttrs) must be preserved.
	if _, ok := merged["nodeAttrs"]; !ok {
		t.Fatalf("expected nodeAttrs to be preserved")
	}

	// tagOwners should union & dedup.
	to := merged["tagOwners"].(map[string][]string)
	wantServer := []string{"autogroup:admin", "tag:ci"}
	if !slices.Equal(to["tag:server"], wantServer) {
		t.Errorf("tagOwners[tag:server] = %v, want %v", to["tag:server"], wantServer)
	}
	if !slices.Equal(to["tag:monitoring"], []string{"autogroup:admin"}) {
		t.Errorf("tagOwners[tag:monitoring] = %v", to["tag:monitoring"])
	}

	// Duplicate grant should not be appended twice.
	grants := merged["grants"].([]any)
	if len(grants) != 2 {
		t.Errorf("len(grants) = %d, want 2", len(grants))
	}

	// autoApprovers.services populated.
	aa := merged["autoApprovers"].(map[string]any)
	svcs := aa["services"].(map[string][]string)
	if !slices.Equal(svcs["svc:grafana"], []string{"tag:monitoring"}) {
		t.Errorf("autoApprovers.services[svc:grafana] = %v", svcs["svc:grafana"])
	}
}

type roundTripHandler struct {
	h http.HandlerFunc
}

func (rt roundTripHandler) RoundTrip(r *http.Request) (*http.Response, error) {
	rec := httptest.NewRecorder()
	rt.h(rec, r)
	return rec.Result(), nil
}

func newTestHTTPClient(h http.HandlerFunc) *http.Client {
	return &http.Client{Transport: roundTripHandler{h: h}}
}

func TestEndToEndSyncOrderingAndIdempotency(t *testing.T) {
	var callOrder []string
	var lastIfMatch string
	updatedTags := map[string][]string{}
	liveACL := `{"groups":{"group:friends":["alice@example.com"]},"tagOwners":{"tag:old":["autogroup:admin"]}}`

	hc := newTestHTTPClient(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/api/v2/oauth/token":
			callOrder = append(callOrder, "oauth")
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"access_token":"tok-123","token_type":"Bearer","expires_in":3600}`))

		case r.Method == http.MethodGet && r.URL.Path == "/api/v2/tailnet/-/acl":
			callOrder = append(callOrder, "get-acl")
			w.Header().Set("ETag", `"etag-1"`)
			_, _ = w.Write([]byte(liveACL))

		case r.Method == http.MethodPost && r.URL.Path == "/api/v2/tailnet/-/acl/validate":
			callOrder = append(callOrder, "validate-acl")
			_, _ = w.Write([]byte(`{}`))

		case r.Method == http.MethodPost && r.URL.Path == "/api/v2/tailnet/-/acl":
			callOrder = append(callOrder, "set-acl")
			lastIfMatch = r.Header.Get("If-Match")
			body, _ := io.ReadAll(r.Body)
			liveACL = string(body)
			_, _ = w.Write(body)

		case r.Method == http.MethodGet && r.URL.Path == "/api/v2/tailnet/-/devices":
			callOrder = append(callOrder, "list-devices")
			_, _ = w.Write([]byte(`{"devices":[
				{"id":"dev-1","hostname":"monitoring","tags":["tag:old"]},
				{"id":"dev-2","hostname":"secrets","tags":["tag:secrets"]},
				{"id":"dev-3","hostname":"ellie-macbook","tags":[]}
			]}`))

		case r.Method == http.MethodPost && strings.HasPrefix(r.URL.Path, "/api/v2/device/") && strings.HasSuffix(r.URL.Path, "/tags"):
			callOrder = append(callOrder, "set-tags:"+r.URL.Path)
			var req struct {
				Tags []string `json:"tags"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			updatedTags[r.URL.Path] = req.Tags
			_, _ = w.Write([]byte(`{}`))

		default:
			t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
			http.Error(w, "not found", http.StatusNotFound)
		}
	})

	dir := t.TempDir()
	basePath := filepath.Join(dir, "base.hujson")
	desiredPath := filepath.Join(dir, "desired.json")

	_ = os.WriteFile(basePath, []byte(`{"groups":{"group:friends":["alice@example.com"]}}`), 0o600)
	_ = os.WriteFile(desiredPath, []byte(`{
		"policy": {
			"tagOwners": {"tag:monitoring": ["autogroup:admin"], "tag:secrets": ["autogroup:admin"]},
			"grants": [{"src": ["tag:monitoring"], "dst": ["tag:secrets"], "ip": ["tcp:9100"]}]
		},
		"deviceTags": {
			"monitoring": ["tag:monitoring"],
			"secrets": ["tag:secrets"],
			"not-provisioned-yet": ["tag:server"]
		}
	}`), 0o600)

	t.Setenv("TS_API_KEY", "")
	t.Setenv("TS_OAUTH_CLIENT_ID", "cid")
	t.Setenv("TS_OAUTH_CLIENT_SECRET", "csec")

	var stdout, stderr bytes.Buffer
	err := run(context.Background(), Options{
		BasePath:    basePath,
		DesiredPath: desiredPath,
		Tailnet:     "-",
		APIURL:      "http://tailscale.test",
		HTTPClient:  hc,
	}, &stdout, &stderr)
	if err != nil {
		t.Fatalf("run failed: %v\nstderr: %s", err, stderr.String())
	}

	// Verify ordering: oauth -> get-acl -> validate-acl -> set-acl -> list-devices -> set-tags (ONLY dev-1, not dev-2 or dev-3).
	wantOrder := []string{
		"oauth",
		"get-acl",
		"validate-acl",
		"set-acl",
		"list-devices",
		"set-tags:/api/v2/device/dev-1/tags",
	}
	if !slices.Equal(callOrder, wantOrder) {
		t.Fatalf("callOrder = %v, want %v", callOrder, wantOrder)
	}
	if lastIfMatch != `"etag-1"` {
		t.Errorf("If-Match = %q, want %q", lastIfMatch, `"etag-1"`)
	}
	if !slices.Equal(updatedTags["/api/v2/device/dev-1/tags"], []string{"tag:monitoring"}) {
		t.Errorf("updated tags = %v", updatedTags)
	}
	if !strings.Contains(stderr.String(), "not-provisioned-yet") {
		t.Errorf("expected warning for missing host in stderr, got: %s", stderr.String())
	}

	// Second run: ACL is now identical so validate-acl and set-acl must be skipped!
	callOrder = nil
	stdout.Reset()
	err = run(context.Background(), Options{
		BasePath:    basePath,
		DesiredPath: desiredPath,
		Tailnet:     "-",
		APIURL:      "http://tailscale.test",
		HTTPClient:  hc,
		SkipTags:    true,
	}, &stdout, &stderr)
	if err != nil {
		t.Fatalf("second run failed: %v", err)
	}
	if !slices.Equal(callOrder, []string{"oauth", "get-acl"}) {
		t.Errorf("second run callOrder = %v, want [oauth get-acl]", callOrder)
	}
}

func TestValidationFailureBlocksApplyAndTags(t *testing.T) {
	var setCalled, devicesCalled bool
	hc := newTestHTTPClient(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/v2/tailnet/-/acl":
			_, _ = w.Write([]byte(`{}`))
		case r.Method == http.MethodPost && r.URL.Path == "/api/v2/tailnet/-/acl/validate":
			// Tailscale returns 200 with a message when ACL tests fail!
			_, _ = w.Write([]byte(`{"message":"acl test failed: ellie cannot reach secrets:443"}`))
		case r.Method == http.MethodPost && r.URL.Path == "/api/v2/tailnet/-/acl":
			setCalled = true
		case r.URL.Path == "/api/v2/tailnet/-/devices":
			devicesCalled = true
		}
	})

	dir := t.TempDir()
	basePath := filepath.Join(dir, "base.hujson")
	desiredPath := filepath.Join(dir, "desired.json")
	_ = os.WriteFile(basePath, []byte(`{"groups":{"group:a":["x@y.com"]}}`), 0o600)
	_ = os.WriteFile(desiredPath, []byte(`{"policy":{},"deviceTags":{"secrets":["tag:secrets"]}}`), 0o600)

	t.Setenv("TS_API_KEY", "tskey-test")
	var stdout, stderr bytes.Buffer
	err := run(context.Background(), Options{
		BasePath:    basePath,
		DesiredPath: desiredPath,
		Tailnet:     "-",
		APIURL:      "http://tailscale.test",
		HTTPClient:  hc,
	}, &stdout, &stderr)
	if err == nil || !strings.Contains(err.Error(), "acl validation rejected") {
		t.Fatalf("expected acl validation error, got: %v", err)
	}
	if setCalled || devicesCalled {
		t.Errorf("expected neither SetACL (%v) nor ListDevices (%v) to be called after validation failure", setCalled, devicesCalled)
	}
}
