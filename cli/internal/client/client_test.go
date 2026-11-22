package client

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strconv"
	"testing"
)

func TestErrorMessage(t *testing.T) {
	cases := map[string]string{
		`{"error":"wrong email or password"}`: "wrong email or password",
		`{"errors":["a","b"]}`:                "a; b",
		`{"errors":[{"detail":"is required","source":{"pointer":"/data/name"}}]}`: "/data/name: is required",
		`not json`: "not json",
		``:         "500 Internal Server Error",
	}
	for body, want := range cases {
		if got := errorMessage([]byte(body), "500 Internal Server Error"); got != want {
			t.Errorf("%q: got %q, want %q", body, got, want)
		}
	}
}

func TestListPagesAndSendsTheKey(t *testing.T) {
	const total = 1203
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer k" {
			w.WriteHeader(401)
			fmt.Fprint(w, `{"error":"no key"}`)
			return
		}
		limit, _ := strconv.Atoi(r.URL.Query().Get("page[limit]"))
		offset, _ := strconv.Atoi(r.URL.Query().Get("page[offset]"))
		if r.URL.Query().Get("filter[name]") != "x" {
			t.Errorf("filter not sent: %s", r.URL.RawQuery)
		}
		rows := []Resource{}
		for i := offset; i < offset+limit && i < total; i++ {
			rows = append(rows, Resource{ID: strconv.Itoa(i), Type: "t", Attributes: map[string]any{}})
		}
		json.NewEncoder(w).Encode(map[string]any{"data": rows})
	}))
	defer srv.Close()

	rows, err := New(srv.URL, "k").List("/things", map[string]string{"name": "x"})
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != total {
		t.Fatalf("got %d rows, want %d", len(rows), total)
	}

	_, err = New(srv.URL, "wrong").List("/things", nil)
	if !IsAuth(err) {
		t.Fatalf("want an auth error, got %v", err)
	}
}

func TestUnreachable(t *testing.T) {
	_, err := New("http://127.0.0.1:1", "").Do("GET", "/", nil, "", "")
	if _, ok := err.(*Unreachable); !ok {
		t.Fatalf("got %T %v", err, err)
	}
}
