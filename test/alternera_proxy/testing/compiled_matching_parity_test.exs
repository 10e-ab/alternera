defmodule AlterneraProxy.Testing.CompiledMatchingParityTest do
  @moduledoc """
  Semantic-parity regression net for compiled test (mock/spy) matching.

  Every condition type × operator the interpreted matcher supports is
  compiled and evaluated through the production runtime path
  (`TestsRuntime.match_against_module/4`, i.e. the same request-component
  extraction proxy traffic uses) and the result is asserted equal to the
  interpreted result — in both directions (a request that should match AND
  one that should not). Compiled matching is authoritative at runtime (no
  interpreted fallback on `:no_match`), so any divergence here is a
  production bug.

  Since 044 both engines evaluate conditions through `AlterneraProxy.Matching`
  (contracts/matching.md §2). Before that the tests evaluator ignored
  `negate`, compared paths with `==` so `api/users` never matched
  `/api/users`, never passed `url` operators through `canonical_operator/2`
  so the editor's `matches` fell through to equality, compared `host equals`
  case-sensitively and treated the `headers` type as unknown. The blocks
  marked with a contract row pin the answer that replaced each of those.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.{TestMatcher, TestsCompiler, TestsRuntime}

  # ---------------------------------------------------------------------------
  # Harness
  # ---------------------------------------------------------------------------

  defp mock_test(conditions, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => Ecto.UUID.generate(),
        "name" => "parity mock",
        "type" => "mock",
        "enabled" => true,
        "priority" => 100,
        "conditions" => conditions,
        "status_code" => 200,
        "response_headers" => %{},
        "response_text_body" => "ok"
      },
      attrs
    )
  end

  defp spy_test(conditions, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => Ecto.UUID.generate(),
        "name" => "parity spy",
        "type" => "spy",
        "enabled" => true,
        "priority" => 100,
        "conditions" => conditions,
        "assertions" => %{}
      },
      attrs
    )
  end

  # The shape TestMatcher.matches?/2 consumes (what an Ash Test record
  # provides). No tenant_id => no variable loading (pure, DB-free).
  defp interpreted_view(test) do
    %{
      id: test["id"],
      host_pattern: test["host_pattern"],
      conditions: test["conditions"],
      priority: test["priority"] || 100,
      enabled: test["enabled"] != false,
      inserted_at: test["inserted_at"]
    }
  end

  # Reference implementation: the interpreted first-match scan over enabled
  # tests in :list_enabled order (priority asc, inserted_at asc).
  defp interpreted_match_id(tests, request) do
    tests
    |> Enum.map(&interpreted_view/1)
    |> Enum.filter(& &1.enabled)
    |> Enum.sort_by(fn t -> {t.priority, sort_ts(t.inserted_at)} end)
    |> Enum.find(&TestMatcher.matches?(&1, request))
    |> case do
      nil -> nil
      t -> t.id
    end
  end

  defp sort_ts(nil), do: 0
  defp sort_ts(%DateTime{} = dt), do: DateTime.to_unix(dt, :microsecond)

  defp compile_module(tests, test_type) do
    tenant = Ecto.UUID.generate()

    {:ok, result} =
      TestsCompiler.compile_tests(tenant, tests, version: 1, test_type: test_type)

    {result.module_name, tenant}
  end

  defp compiled_match_id({module, tenant}, test_type, request) do
    case TestsRuntime.match_against_module(module, test_type, tenant, request) do
      {:ok, data, _match_info} -> data.id
      {:error, :no_match} -> nil
      {:error, :no_host_tests} -> nil
      {:fallback, :interpreted} -> flunk("compiled module raised and fell back to interpreted")
    end
  end

  # Compile once, then assert compiled == interpreted for each request, and
  # that the shared result is what we expect.
  defp assert_parity(tests, request_expectations) when is_list(request_expectations) do
    compiled = compile_module(tests, :mock)

    for {request, expected_match?} <- request_expectations do
      interpreted = interpreted_match_id(tests, request)
      compiled_id = compiled_match_id(compiled, :mock, request)

      assert compiled_id == interpreted,
             "compiled/interpreted diverged for request #{inspect(request)}: " <>
               "compiled=#{inspect(compiled_id)} interpreted=#{inspect(interpreted)}"

      assert interpreted != nil == expected_match?,
             "expected match?=#{expected_match?} for request #{inspect(request)}, " <>
               "got #{inspect(interpreted)}"
    end
  end

  # Single-condition convenience: one test with the given condition; verify
  # both a matching and a non-matching request.
  defp condition_parity(condition, matching_request, non_matching_request) do
    tests = [mock_test([condition])]
    assert_parity(tests, [{matching_request, true}, {non_matching_request, false}])
  end

  defp base_request(overrides \\ %{}) do
    Map.merge(
      %{
        method: "GET",
        path: "/api/users",
        host: "example.com",
        headers: %{
          "host" => "example.com",
          "X-Token" => "secret",
          "content-type" => "application/json"
        },
        query_string: "a=1&b=2",
        query_params: %{"a" => "1", "b" => "2"},
        scheme: "https",
        port: 443,
        client_ip: "10.0.0.1",
        body: nil
      },
      overrides
    )
  end

  # ---------------------------------------------------------------------------
  # url conditions
  # ---------------------------------------------------------------------------

  describe "url condition parity" do
    test "equals" do
      condition_parity(
        %{
          "type" => "url",
          "operator" => "equals",
          "pattern" => "https://example.com/api/users?a=1&b=2"
        },
        base_request(),
        base_request(%{query_string: "a=9", query_params: %{"a" => "9"}})
      )
    end

    test "equals with explicit default port in pattern (normalization)" do
      condition_parity(
        %{
          "type" => "url",
          "operator" => "equals",
          "pattern" => "https://example.com:443/api/users?a=1&b=2"
        },
        base_request(),
        base_request(%{port: 8443})
      )
    end

    test "equals_without_query ignores query differences" do
      condition_parity(
        %{
          "type" => "url",
          "operator" => "equals_without_query",
          "pattern" => "https://example.com/api/users?zzz=9"
        },
        base_request(%{query_string: "other=1", query_params: %{"other" => "1"}}),
        base_request(%{path: "/api/other"})
      )
    end

    test "path equals_with_query compares the query string" do
      condition_parity(
        %{"type" => "path", "operator" => "equals_with_query", "pattern" => "/api/users?a=1&b=2"},
        base_request(),
        base_request(%{query_string: "b=2&a=1", query_params: %{"b" => "2", "a" => "1"}})
      )
    end

    test "path equals ignores a query on the pattern" do
      condition_parity(
        %{"type" => "path", "operator" => "equals", "pattern" => "/api/users?zzz=9"},
        base_request(),
        base_request(%{path: "/api/other"})
      )
    end

    test "starts_with" do
      condition_parity(
        %{"type" => "url", "operator" => "starts_with", "pattern" => "https://example.com/api"},
        base_request(),
        base_request(%{path: "/other"})
      )
    end

    test "starts_with pattern without path (normalization appends /, pinning the host)" do
      # normalize_url("https://example.com") => "https://example.com/", so a
      # longer hostname can NOT prefix-extend the pattern. Both engines must
      # agree on the exact-host match and the extended-host reject.
      condition_parity(
        %{"type" => "url", "operator" => "starts_with", "pattern" => "https://example.com"},
        base_request(),
        base_request(%{
          host: "example.com.evil.com",
          headers: %{"host" => "example.com.evil.com"}
        })
      )
    end

    test "contains" do
      condition_parity(
        %{"type" => "url", "operator" => "contains", "pattern" => "example.com/api"},
        base_request(),
        base_request(%{path: "/nope", host: "other.org", headers: %{"host" => "other.org"}})
      )
    end

    test "regex" do
      condition_parity(
        %{"type" => "url", "operator" => "regex", "pattern" => "^https://example\\.com/api/.*$"},
        base_request(),
        base_request(%{scheme: "http", port: 80})
      )
    end

    test "invalid regex never matches" do
      tests = [mock_test([%{"type" => "url", "operator" => "regex", "pattern" => "(["}])]
      assert_parity(tests, [{base_request(), false}])
    end

    test "wildcard" do
      condition_parity(
        %{"type" => "url", "operator" => "wildcard", "pattern" => "https://*.com/api/*"},
        base_request(),
        base_request(%{host: "example.org", headers: %{"host" => "example.org"}})
      )
    end

    test "unknown operator falls back to equals" do
      condition_parity(
        %{
          "type" => "url",
          "operator" => "frobnicate",
          "pattern" => "https://example.com/api/users?a=1&b=2"
        },
        base_request(),
        base_request(%{path: "/api/other"})
      )
    end
  end

  # ---------------------------------------------------------------------------
  # host conditions
  # ---------------------------------------------------------------------------

  describe "host condition parity" do
    test "equals" do
      condition_parity(
        %{"type" => "host", "operator" => "equals", "value" => "example.com"},
        base_request(),
        base_request(%{host: "other.org", headers: %{"host" => "other.org"}})
      )
    end

    test "starts_with" do
      condition_parity(
        %{"type" => "host", "operator" => "starts_with", "value" => "exam"},
        base_request(),
        base_request(%{host: "other.org", headers: %{"host" => "other.org"}})
      )
    end

    test "contains" do
      condition_parity(
        %{"type" => "host", "operator" => "contains", "value" => "ample"},
        base_request(),
        base_request(%{host: "other.org", headers: %{"host" => "other.org"}})
      )
    end

    test "regex is case-sensitive" do
      condition_parity(
        %{"type" => "host", "operator" => "regex", "value" => "^ex.*com$"},
        base_request(),
        base_request(%{host: "EXAMPLE.COM", headers: %{"host" => "EXAMPLE.COM"}})
      )
    end

    test "wildcard is case-insensitive" do
      condition_parity(
        %{"type" => "host", "operator" => "wildcard", "value" => "EX*.COM"},
        base_request(),
        base_request(%{host: "other.org", headers: %{"host" => "other.org"}})
      )
    end

    test "value with port never matches the port-stripped request host" do
      tests = [
        mock_test([%{"type" => "host", "operator" => "equals", "value" => "example.com:8080"}])
      ]

      assert_parity(tests, [{base_request(%{port: 8080}), false}])
    end

    # Wildcard host conditions go through HostPattern: `*.example.com` is the
    # suffix tier (any depth below, never the apex) and the request host is
    # normalised (case, trailing dot).
    for operator <- ["wildcard", "matches"] do
      test "#{operator} *.example.com: any depth below, not the apex, trailing dot" do
        tests = [
          mock_test([
            %{"type" => "host", "operator" => unquote(operator), "value" => "*.example.com"}
          ])
        ]

        assert_parity(tests, [
          {host_request("a.b.example.com"), true},
          {host_request("example.com"), false},
          {host_request("API.EXAMPLE.COM."), true}
        ])
      end
    end

    test "equals ignores a trailing dot on the request host" do
      tests = [mock_test([%{"type" => "host", "operator" => "equals", "value" => "Example.com"}])]

      assert_parity(tests, [
        {host_request("EXAMPLE.COM."), true},
        {host_request("example.org"), false}
      ])
    end
  end

  defp host_request(host), do: base_request(%{host: host, headers: %{"host" => host}})

  # ---------------------------------------------------------------------------
  # path conditions
  # ---------------------------------------------------------------------------

  describe "path condition parity" do
    test "equals" do
      condition_parity(
        %{"type" => "path", "operator" => "equals", "pattern" => "/api/users"},
        base_request(),
        base_request(%{path: "/api/users/42"})
      )
    end

    test "starts_with" do
      condition_parity(
        %{"type" => "path", "operator" => "starts_with", "pattern" => "/api"},
        base_request(),
        base_request(%{path: "/other"})
      )
    end

    test "contains" do
      condition_parity(
        %{"type" => "path", "operator" => "contains", "pattern" => "users"},
        base_request(),
        base_request(%{path: "/api/things"})
      )
    end

    test "regex" do
      condition_parity(
        %{"type" => "path", "operator" => "regex", "pattern" => "^/api/[a-z]+$"},
        base_request(),
        base_request(%{path: "/api/USERS"})
      )
    end

    test "wildcard" do
      condition_parity(
        %{"type" => "path", "operator" => "wildcard", "pattern" => "/api/*"},
        base_request(),
        base_request(%{path: "/other/users"})
      )
    end

    test "pattern via value key" do
      condition_parity(
        %{"type" => "path", "operator" => "equals", "value" => "/api/users"},
        base_request(),
        base_request(%{path: "/api/other"})
      )
    end

    test "unknown operator falls back to equals" do
      condition_parity(
        %{"type" => "path", "operator" => "banana", "pattern" => "/api/users"},
        base_request(),
        base_request(%{path: "/api/users/42"})
      )
    end
  end

  # ---------------------------------------------------------------------------
  # method conditions
  # ---------------------------------------------------------------------------

  describe "method condition parity" do
    test "single value, case-insensitive" do
      condition_parity(
        %{"type" => "method", "value" => "get"},
        base_request(),
        base_request(%{method: "POST"})
      )
    end

    test "list of methods" do
      condition_parity(
        %{"type" => "method", "value" => ["POST", "GET"]},
        base_request(),
        base_request(%{method: "PUT"})
      )
    end

    test "list that does not include the request method" do
      tests = [mock_test([%{"type" => "method", "value" => ["POST", "PUT"]}])]
      assert_parity(tests, [{base_request(), false}])
    end

    test "method condition without a value key never matches" do
      tests = [mock_test([%{"type" => "method"}])]
      assert_parity(tests, [{base_request(), false}])
    end
  end

  # ---------------------------------------------------------------------------
  # header conditions
  # ---------------------------------------------------------------------------

  describe "header condition parity" do
    test "equals with case-insensitive field lookup" do
      condition_parity(
        %{"type" => "header", "field" => "X-TOKEN", "operator" => "equals", "value" => "secret"},
        base_request(),
        base_request(%{headers: %{"host" => "example.com", "X-Token" => "wrong"}})
      )
    end

    test "existence check (nil value)" do
      condition_parity(
        %{"type" => "header", "field" => "x-token"},
        base_request(),
        base_request(%{headers: %{"host" => "example.com"}})
      )
    end

    test "empty-string expected value is a presence check, like a nil one" do
      # The editor writes `"value" => ""` for a condition whose author filled
      # in the field name alone, so a blank reads as "the header is present" —
      # the same rule the pipelines engine applies. It used to compare
      # `actual || ""` against `""`, which matched the requests WITHOUT the
      # header and skipped the ones with it: the exact inverse.
      tests = [
        mock_test([
          %{"type" => "header", "field" => "x-token", "operator" => "equals", "value" => ""}
        ])
      ]

      assert_parity(tests, [
        {base_request(), true},
        {base_request(%{headers: %{"host" => "example.com"}}), false}
      ])
    end

    test "contains" do
      condition_parity(
        %{
          "type" => "header",
          "field" => "content-type",
          "operator" => "contains",
          "value" => "json"
        },
        base_request(),
        base_request(%{headers: %{"host" => "example.com", "content-type" => "text/plain"}})
      )
    end

    test "starts_with" do
      condition_parity(
        %{
          "type" => "header",
          "field" => "content-type",
          "operator" => "starts_with",
          "value" => "application/"
        },
        base_request(),
        base_request(%{headers: %{"host" => "example.com", "content-type" => "text/plain"}})
      )
    end

    test "ends_with is not a supported operator and falls back to equals" do
      condition_parity(
        %{
          "type" => "header",
          "field" => "content-type",
          "operator" => "ends_with",
          "value" => "application/json"
        },
        base_request(),
        base_request(%{
          headers: %{"host" => "example.com", "content-type" => "x-application/json-x"}
        })
      )

      # a true suffix (not the full value) does not match under equals fallback
      tests = [
        mock_test([
          %{
            "type" => "header",
            "field" => "content-type",
            "operator" => "ends_with",
            "value" => "/json"
          }
        ])
      ]

      assert_parity(tests, [{base_request(), false}])
    end

    test "regex" do
      condition_parity(
        %{"type" => "header", "field" => "x-token", "operator" => "regex", "value" => "^sec"},
        base_request(),
        base_request(%{headers: %{"host" => "example.com", "X-Token" => "other"}})
      )
    end

    test "field via name key" do
      condition_parity(
        %{"type" => "header", "name" => "x-token", "operator" => "equals", "value" => "secret"},
        base_request(),
        base_request(%{headers: %{"host" => "example.com"}})
      )
    end

    test "two header equals conditions must both hold" do
      tests = [
        mock_test([
          %{
            "type" => "header",
            "field" => "x-token",
            "operator" => "equals",
            "value" => "secret"
          },
          %{
            "type" => "header",
            "field" => "content-type",
            "operator" => "equals",
            "value" => "application/json"
          }
        ])
      ]

      assert_parity(tests, [
        {base_request(), true},
        {base_request(%{headers: %{"host" => "example.com", "X-Token" => "secret"}}), false}
      ])
    end
  end

  # ---------------------------------------------------------------------------
  # query conditions
  # ---------------------------------------------------------------------------

  describe "query condition parity" do
    test "equals" do
      condition_parity(
        %{"type" => "query", "field" => "a", "operator" => "equals", "value" => "1"},
        base_request(),
        base_request(%{query_string: "a=2", query_params: %{"a" => "2"}})
      )
    end

    test "existence check (nil value)" do
      condition_parity(
        %{"type" => "query", "field" => "b"},
        base_request(),
        base_request(%{query_string: "a=1", query_params: %{"a" => "1"}})
      )
    end

    test "contains" do
      condition_parity(
        %{"type" => "query", "field" => "a", "operator" => "contains", "value" => "1"},
        base_request(%{query_string: "a=x1y", query_params: %{"a" => "x1y"}}),
        base_request(%{query_string: "a=zzz", query_params: %{"a" => "zzz"}})
      )
    end

    test "query params come from query_string only (parity with interpreted)" do
      # A request map carrying query_params but no query_string cannot match
      # query conditions in interpreted mode — compiled must agree.
      tests = [
        mock_test([%{"type" => "query", "field" => "a", "operator" => "equals", "value" => "1"}])
      ]

      request =
        base_request(%{query_string: nil, query_params: %{"a" => "1"}})
        |> Map.delete(:query_string)

      assert_parity(tests, [{request, false}])
    end

    test "empty-string expected value is a presence check, like a nil one" do
      # See the header case above: a blank value means "the parameter is
      # there", not "the parameter equals the empty string".
      tests = [
        mock_test([%{"type" => "query", "field" => "zz", "operator" => "equals", "value" => ""}])
      ]

      assert_parity(tests, [
        {base_request(%{query_string: "zz=1", query_params: %{"zz" => "1"}}), true},
        {base_request(), false}
      ])
    end
  end

  # ---------------------------------------------------------------------------
  # protocol / port / client_ip / boolean conditions
  # ---------------------------------------------------------------------------

  describe "protocol condition parity" do
    test "https matches, http does not" do
      condition_parity(
        %{"type" => "protocol", "value" => "https"},
        base_request(),
        base_request(%{scheme: "http", port: 80})
      )
    end

    test "value is downcased before comparison" do
      condition_parity(
        %{"type" => "protocol", "value" => "HTTPS"},
        base_request(),
        base_request(%{scheme: "http", port: 80})
      )
    end

    test "request without scheme defaults to http" do
      tests = [mock_test([%{"type" => "protocol", "value" => "http"}])]
      request = base_request() |> Map.delete(:scheme) |> Map.delete(:port)
      assert_parity(tests, [{request, true}])
    end
  end

  describe "port condition parity" do
    test "integer value" do
      condition_parity(
        %{"type" => "port", "value" => 443},
        base_request(),
        base_request(%{port: 8443})
      )
    end

    test "string value" do
      condition_parity(
        %{"type" => "port", "value" => "443"},
        base_request(),
        base_request(%{port: 8443})
      )
    end

    test "non-numeric string value never matches" do
      tests = [mock_test([%{"type" => "port", "value" => "44x"}])]
      assert_parity(tests, [{base_request(), false}])
    end

    test "port derived from scheme when absent" do
      tests = [mock_test([%{"type" => "port", "value" => 443}])]
      request = base_request() |> Map.delete(:port) |> Map.put(:headers, %{})
      assert_parity(tests, [{request, true}])
    end
  end

  describe "proxy_user condition parity" do
    @user_id "5b0c3a1e-4a3f-4c1d-9d59-2b7f6f0f1a11"
    @other_id "0e1b8f7c-2d3a-4e5f-8a9b-1c2d3e4f5a6b"

    test "matches the authenticated proxy user only" do
      condition_parity(
        %{"type" => "proxy_user", "value" => @user_id},
        base_request(%{auth_info: %{proxy_user_id: @user_id}}),
        base_request(%{auth_info: %{proxy_user_id: @other_id}})
      )
    end

    test "a request with no proxy user never matches" do
      tests = [mock_test([%{"type" => "proxy_user", "value" => @user_id}])]

      assert_parity(tests, [
        {base_request(), false},
        {base_request(%{auth_info: nil}), false},
        {base_request(%{auth_info: %{method: :reverse_site}}), false}
      ])
    end

    test "a blank value matches nothing" do
      tests = [mock_test([%{"type" => "proxy_user", "value" => ""}])]
      assert_parity(tests, [{base_request(%{auth_info: %{proxy_user_id: @user_id}}), false}])
    end
  end

  describe "client_ip condition parity" do
    test "equals" do
      condition_parity(
        %{"type" => "client_ip", "operator" => "equals", "value" => "10.0.0.1"},
        base_request(),
        base_request(%{client_ip: "9.9.9.9"})
      )
    end

    test "pattern key variant" do
      condition_parity(
        %{"type" => "client_ip", "operator" => "equals", "pattern" => "10.0.0.1"},
        base_request(),
        base_request(%{client_ip: "9.9.9.9"})
      )
    end

    test "starts_with" do
      condition_parity(
        %{"type" => "client_ip", "operator" => "starts_with", "value" => "10.0."},
        base_request(),
        base_request(%{client_ip: "192.168.0.1"})
      )
    end

    test "contains" do
      condition_parity(
        %{"type" => "client_ip", "operator" => "contains", "value" => "0.0"},
        base_request(),
        base_request(%{client_ip: "192.168.11.11"})
      )
    end

    test "regex" do
      condition_parity(
        %{"type" => "client_ip", "operator" => "regex", "value" => "^10\\."},
        base_request(),
        base_request(%{client_ip: "192.168.0.1"})
      )
    end

    test "wildcard" do
      condition_parity(
        %{"type" => "client_ip", "operator" => "wildcard", "value" => "10.*"},
        base_request(),
        base_request(%{client_ip: "192.168.0.1"})
      )
    end

    test "in_list" do
      condition_parity(
        %{"type" => "client_ip", "operator" => "in_list", "value" => "10.0.0.1, 10.0.0.2"},
        base_request(%{client_ip: "10.0.0.2"}),
        base_request(%{client_ip: "10.0.0.3"})
      )
    end

    test "request without client_ip never matches a concrete ip" do
      tests = [
        mock_test([%{"type" => "client_ip", "operator" => "equals", "value" => "10.0.0.1"}])
      ]

      assert_parity(tests, [{Map.delete(base_request(), :client_ip), false}])
    end
  end

  describe "boolean condition parity" do
    test "ssl true/false" do
      condition_parity(
        %{"type" => "boolean", "field" => "ssl", "value" => true},
        base_request(),
        base_request(%{scheme: "http", port: 80})
      )
    end

    test "string boolean values are parsed" do
      condition_parity(
        %{"type" => "boolean", "field" => "ssl", "value" => "true"},
        base_request(),
        base_request(%{scheme: "http", port: 80})
      )
    end

    test "has_request_body" do
      condition_parity(
        %{"type" => "boolean", "field" => "has_request_body", "value" => "1"},
        base_request(%{body: "data"}),
        base_request()
      )
    end

    test "has_request_body answers from what the head declares, not the placeholder body" do
      # A codec matches before the body has arrived: `:body` is empty and
      # `:has_body` says whether one is on its way.
      condition_parity(
        %{"type" => "boolean", "field" => "has_request_body", "value" => true},
        base_request(%{body: <<>>, has_body: true}),
        base_request(%{body: <<>>, has_body: false})
      )

      condition_parity(
        %{"type" => "boolean", "field" => "has_request_body", "value" => false},
        base_request(%{body: <<>>, has_body: false}),
        base_request(%{body: <<>>, has_body: true})
      )
    end

    test "has_query_params" do
      condition_parity(
        %{"type" => "boolean", "field" => "has_query_params", "value" => true},
        base_request(),
        base_request(%{query_string: "", query_params: %{}})
      )
    end

    test "unknown field is always false" do
      # expected false matches every request; expected true matches none
      matches_all = [mock_test([%{"type" => "boolean", "field" => "made_up", "value" => false}])]
      assert_parity(matches_all, [{base_request(), true}])

      matches_none = [mock_test([%{"type" => "boolean", "field" => "made_up", "value" => true}])]
      assert_parity(matches_none, [{base_request(), false}])
    end
  end

  # ---------------------------------------------------------------------------
  # body conditions
  # ---------------------------------------------------------------------------

  describe "request_body condition parity" do
    test "contains (default operator)" do
      condition_parity(
        %{"type" => "request_body", "value" => "hello"},
        base_request(%{body: "say hello world"}),
        base_request(%{body: "goodbye"})
      )
    end

    test "equals" do
      condition_parity(
        %{"type" => "request_body", "operator" => "equals", "value" => "exact"},
        base_request(%{body: "exact"}),
        base_request(%{body: "exact-not"})
      )
    end

    test "regex" do
      condition_parity(
        %{"type" => "request_body", "operator" => "regex", "value" => "^h.llo"},
        base_request(%{body: "hello there"}),
        base_request(%{body: "nope"})
      )
    end

    test "body via request_body key" do
      condition_parity(
        %{"type" => "request_body", "value" => "hello"},
        base_request() |> Map.delete(:body) |> Map.put(:request_body, "hello"),
        base_request()
      )
    end
  end

  describe "request_body_json condition parity" do
    test "json_path with expected value (case-insensitive strings)" do
      condition_parity(
        %{
          "type" => "request_body_json",
          "operator" => "json_path",
          "json_path" => "$.user.name",
          "expected_value" => "ALICE"
        },
        base_request(%{body: ~s({"user":{"name":"alice"}})}),
        base_request(%{body: ~s({"user":{"name":"bob"}})})
      )
    end

    test "existence check" do
      condition_parity(
        %{"type" => "request_body_json", "json_path" => "$.token"},
        base_request(%{body: ~s({"token":"x"})}),
        base_request(%{body: ~s({"other":"x"})})
      )
    end

    test "numeric comparison via strings" do
      condition_parity(
        %{
          "type" => "request_body_json",
          "json_path" => "$.count",
          "expected_value" => "42"
        },
        base_request(%{body: ~s({"count":42})}),
        base_request(%{body: ~s({"count":41})})
      )
    end

    test "non-JSON body never matches" do
      tests = [mock_test([%{"type" => "request_body_json", "json_path" => "$.a"}])]
      assert_parity(tests, [{base_request(%{body: "not json"}), false}])
    end
  end

  describe "request_body_xml condition parity" do
    test "existence check" do
      condition_parity(
        %{"type" => "request_body_xml", "xpath" => "//user"},
        base_request(%{body: "<root><user>alice</user></root>"}),
        base_request(%{body: "<root><other/></root>"})
      )
    end

    test "text value" do
      condition_parity(
        %{"type" => "request_body_xml", "xpath" => "//user", "expected_value" => "alice"},
        base_request(%{body: "<root><user>alice</user></root>"}),
        base_request(%{body: "<root><user>bob</user></root>"})
      )
    end

    test "invalid XML never matches" do
      tests = [mock_test([%{"type" => "request_body_xml", "xpath" => "//user"}])]
      assert_parity(tests, [{base_request(%{body: "<root><user"}), false}])
    end
  end

  # ---------------------------------------------------------------------------
  # contracts/matching.md §2 rows that changed for tests
  # ---------------------------------------------------------------------------

  # §2 "negate": honoured everywhere. The tests evaluator never read it, so a
  # negated condition matched exactly the requests it was meant to exclude.
  describe "negate on tests" do
    test "negated path equals" do
      condition_parity(
        %{"type" => "path", "operator" => "equals", "pattern" => "/api/users", "negate" => true},
        base_request(%{path: "/other"}),
        base_request()
      )
    end

    test "negated method" do
      condition_parity(
        %{"type" => "method", "value" => "GET", "negate" => true},
        base_request(%{method: "POST"}),
        base_request()
      )
    end

    test "negated header equals" do
      condition_parity(
        %{
          "type" => "header",
          "field" => "x-token",
          "operator" => "equals",
          "value" => "secret",
          "negate" => true
        },
        base_request(%{headers: %{"host" => "example.com", "X-Token" => "other"}}),
        base_request()
      )
    end

    test "negated host equals" do
      condition_parity(
        %{"type" => "host", "operator" => "equals", "value" => "example.com", "negate" => true},
        base_request(%{host: "other.org", headers: %{"host" => "other.org"}}),
        base_request()
      )
    end

    test "negated url equals_without_query" do
      condition_parity(
        %{
          "type" => "url",
          "operator" => "equals_without_query",
          "pattern" => "https://example.com/api/users",
          "negate" => true
        },
        base_request(%{path: "/other"}),
        base_request()
      )
    end

    # §1: the string "true" inverts too.
    test "the flag may arrive as the string \"true\"" do
      condition_parity(
        %{"type" => "path", "operator" => "starts_with", "pattern" => "/api", "negate" => "true"},
        base_request(%{path: "/other"}),
        base_request()
      )
    end

    test "negate: false is the plain condition" do
      condition_parity(
        %{"type" => "path", "operator" => "equals", "pattern" => "/api/users", "negate" => false},
        base_request(),
        base_request(%{path: "/other"})
      )
    end

    # §3: a negated condition is never baked, so a negated test behind a
    # plain one with the same head still falls through correctly.
    test "a negated and a plain condition in one test" do
      tests = [
        mock_test([
          %{"type" => "path", "operator" => "starts_with", "pattern" => "/api"},
          %{"type" => "method", "value" => "DELETE", "negate" => true}
        ])
      ]

      assert_parity(tests, [
        {base_request(), true},
        {base_request(%{method: "DELETE"}), false},
        {base_request(%{path: "/other"}), false}
      ])
    end
  end

  # §2 "path equals / starts_with": leading / tolerated. Tests compared with
  # `==`, so a pattern typed without the slash never matched.
  describe "path leading slash tolerated" do
    test "equals without a leading slash" do
      condition_parity(
        %{"type" => "path", "operator" => "equals", "pattern" => "api/users"},
        base_request(),
        base_request(%{path: "/api/users/42"})
      )
    end

    test "starts_with without a leading slash" do
      condition_parity(
        %{"type" => "path", "operator" => "starts_with", "pattern" => "api"},
        base_request(),
        base_request(%{path: "/other"})
      )
    end

    test "equals with the value key and no leading slash" do
      condition_parity(
        %{"type" => "path", "operator" => "equals", "value" => "api/users"},
        base_request(),
        base_request(%{path: "/api/other"})
      )
    end
  end

  # §2 "url operator": goes through canonical_operator/2, `matches` ⇒
  # wildcard. Tests skipped it, so the editor's `matches` fell back to
  # equality and a wildcard URL never matched.
  describe "url matches is wildcard" do
    test "matches" do
      condition_parity(
        %{"type" => "url", "operator" => "matches", "pattern" => "https://*.com/api/*"},
        base_request(),
        base_request(%{host: "example.org", headers: %{"host" => "example.org"}})
      )
    end
  end

  # §2 "host equals": case-insensitive. Tests compared `value == host`.
  describe "host equals case-insensitive" do
    test "an upper-case value matches a lower-case host" do
      condition_parity(
        %{"type" => "host", "operator" => "equals", "value" => "EXAMPLE.com"},
        base_request(),
        base_request(%{host: "other.org", headers: %{"host" => "other.org"}})
      )
    end

    test "a lower-case value matches an upper-case host" do
      condition_parity(
        %{"type" => "host", "operator" => "equals", "value" => "example.com"},
        base_request(%{host: "Example.COM", headers: %{"host" => "Example.COM"}}),
        base_request(%{host: "other.org", headers: %{"host" => "other.org"}})
      )
    end

    # §3 "host": the head bakes the downcased value, so the host gate agrees.
    test "has_tests_for_host? answers for the downcased host" do
      {mod, _} =
        compile_module(
          [mock_test([%{"type" => "host", "operator" => "equals", "value" => "EXAMPLE.com"}])],
          :mock
        )

      assert mod.has_tests_for_host?("example.com")
      refute mod.has_tests_for_host?("other.org")
    end
  end

  # §2 "header / headers": both read, `header` written. The tests evaluator
  # had no `headers` clause, so a condition written by the pipeline editor's
  # shape never matched.
  describe "headers type accepted" do
    test "headers equals with the field key" do
      condition_parity(
        %{"type" => "headers", "field" => "X-TOKEN", "operator" => "equals", "value" => "secret"},
        base_request(),
        base_request(%{headers: %{"host" => "example.com", "X-Token" => "wrong"}})
      )
    end

    # §1: header name precedence pattern, name, key, field.
    test "headers with the pipeline editor's pattern key" do
      condition_parity(
        %{
          "type" => "headers",
          "pattern" => "X-Token",
          "operator" => "equals",
          "value" => "secret"
        },
        base_request(),
        base_request(%{headers: %{"host" => "example.com"}})
      )
    end

    test "headers presence with an empty value" do
      condition_parity(
        %{"type" => "headers", "name" => "x-token", "operator" => "equals", "value" => ""},
        base_request(),
        base_request(%{headers: %{"host" => "example.com"}})
      )
    end
  end

  # ---------------------------------------------------------------------------
  # unknown types, disabled conditions, empty conditions
  # ---------------------------------------------------------------------------

  describe "condition edge cases" do
    test "unknown condition type never matches (no compiled over-match)" do
      tests = [mock_test([%{"type" => "quantum_entanglement", "value" => "yes"}])]
      assert_parity(tests, [{base_request(), false}])
    end

    test "disabled failing condition is ignored" do
      tests = [
        mock_test([
          %{"type" => "path", "operator" => "equals", "pattern" => "/api/users"},
          %{
            "type" => "client_ip",
            "operator" => "equals",
            "value" => "1.2.3.4",
            "enabled" => false
          }
        ])
      ]

      assert_parity(tests, [
        {base_request(), true},
        {base_request(%{path: "/nope"}), false}
      ])
    end

    test "all conditions disabled matches everything" do
      tests = [
        mock_test([
          %{"type" => "path", "operator" => "equals", "pattern" => "/nope", "enabled" => false}
        ])
      ]

      assert_parity(tests, [{base_request(), true}])
    end

    test "empty conditions never match" do
      for empty <- [%{}, []] do
        tests = [mock_test(empty)]
        assert_parity(tests, [{base_request(), false}])
      end
    end

    test "conditions stored as a map of condition objects" do
      tests = [
        mock_test(%{
          "0" => %{"type" => "path", "operator" => "starts_with", "pattern" => "/api"},
          "1" => %{"type" => "method", "value" => "GET"}
        })
      ]

      assert_parity(tests, [
        {base_request(), true},
        {base_request(%{method: "DELETE"}), false}
      ])
    end
  end

  # ---------------------------------------------------------------------------
  # ordering and fall-through across tests
  # ---------------------------------------------------------------------------

  describe "multi-test ordering parity" do
    test "lower priority number wins regardless of host specificity" do
      any_host =
        mock_test(
          [%{"type" => "path", "operator" => "contains", "pattern" => "users"}],
          %{"name" => "any host", "priority" => 1}
        )

      specific_host =
        mock_test(
          [%{"type" => "host", "operator" => "equals", "value" => "example.com"}],
          %{"name" => "specific host", "priority" => 50}
        )

      tests = [specific_host, any_host]
      assert_parity(tests, [{base_request(), true}])
      assert interpreted_match_id(tests, base_request()) == any_host["id"]
    end

    test "a higher-priority head match whose body conditions fail must not block lower-priority tests" do
      blocker =
        mock_test(
          [
            %{"type" => "path", "operator" => "equals", "pattern" => "/api/users"},
            %{"type" => "client_ip", "operator" => "equals", "value" => "1.2.3.4"}
          ],
          %{"name" => "blocker", "priority" => 1}
        )

      fallback =
        mock_test(
          [%{"type" => "method", "value" => "GET"}],
          %{"name" => "fallback", "priority" => 2}
        )

      tests = [blocker, fallback]
      assert_parity(tests, [{base_request(), true}])
      assert interpreted_match_id(tests, base_request()) == fallback["id"]
    end

    test "priority ties break by inserted_at ascending" do
      older =
        mock_test(
          [%{"type" => "method", "value" => "GET"}],
          %{"name" => "older", "inserted_at" => ~U[2026-01-01 00:00:00.000000Z]}
        )

      newer =
        mock_test(
          [%{"type" => "method", "value" => "GET"}],
          %{"name" => "newer", "inserted_at" => ~U[2026-02-01 00:00:00.000000Z]}
        )

      tests = [newer, older]
      assert_parity(tests, [{base_request(), true}])
      assert interpreted_match_id(tests, base_request()) == older["id"]
    end

    test "a disabled test is skipped and the next test matches" do
      disabled =
        mock_test(
          [%{"type" => "method", "value" => "GET"}],
          %{"name" => "disabled", "priority" => 1, "enabled" => false}
        )

      active =
        mock_test(
          [%{"type" => "method", "value" => "GET"}],
          %{"name" => "active", "priority" => 2}
        )

      tests = [disabled, active]
      assert_parity(tests, [{base_request(), true}])
      assert interpreted_match_id(tests, base_request()) == active["id"]
    end
  end

  # ---------------------------------------------------------------------------
  # Head-disjointness analysis
  #
  # The compiler drops a test's fallthrough edge when no LATER test's head can
  # match the same request. Each case below puts a test whose body check fails
  # (compile-time disabled) in front of a later test, so a wrongly-dropped edge
  # shows up as compiled returning nil where interpreted finds the later test.
  # ---------------------------------------------------------------------------

  describe "fallthrough parity across head shapes" do
    defp shadowed_pair(first_conditions, second_conditions, request) do
      first =
        mock_test(first_conditions, %{"name" => "first", "priority" => 1, "enabled" => false})

      second = mock_test(second_conditions, %{"name" => "second", "priority" => 2})

      tests = [first, second]
      assert_parity(tests, [{request, true}])
      assert interpreted_match_id(tests, request) == second["id"]
    end

    test "overlapping paths: literal in front of a prefix" do
      shadowed_pair(
        [%{"type" => "path", "operator" => "equals", "pattern" => "/api/users"}],
        [%{"type" => "path", "operator" => "starts_with", "pattern" => "/api"}],
        base_request()
      )
    end

    test "overlapping prefixes: one extends the other" do
      shadowed_pair(
        [%{"type" => "path", "operator" => "starts_with", "pattern" => "/api/us"}],
        [%{"type" => "path", "operator" => "starts_with", "pattern" => "/api"}],
        base_request()
      )
    end

    test "identical heads share a clause and still fall through in order" do
      shadowed_pair(
        [%{"type" => "url", "operator" => "equals_without_query", "pattern" => url()}],
        [%{"type" => "url", "operator" => "equals_without_query", "pattern" => url()}],
        base_request()
      )
    end

    test "a broad later test is still reachable behind a fully-pinned head" do
      shadowed_pair(
        [
          %{"type" => "method", "value" => "GET"},
          %{"type" => "host", "operator" => "equals", "value" => "example.com"},
          %{"type" => "path", "operator" => "equals", "pattern" => "/api/users"},
          %{"type" => "header", "field" => "X-Token", "operator" => "equals", "value" => "secret"}
        ],
        [%{"type" => "path", "operator" => "contains", "pattern" => "api"}],
        base_request()
      )
    end

    test "url starts_with in front of an overlapping url equals" do
      shadowed_pair(
        [%{"type" => "url", "operator" => "starts_with", "pattern" => "https://example.com/api"}],
        [%{"type" => "url", "operator" => "equals", "pattern" => url() <> "?a=1&b=2"}],
        base_request()
      )
    end

    test "nurl and nurl_nq constraints are correlated, not independent" do
      # One head pins the full normalized url, the other the query-stripped
      # one — different slots, so they must not be treated as disjoint.
      shadowed_pair(
        [%{"type" => "url", "operator" => "equals", "pattern" => url() <> "?a=1&b=2"}],
        [%{"type" => "url", "operator" => "equals_without_query", "pattern" => url()}],
        base_request()
      )
    end

    test "different header values for the same key are disjoint (no later match)" do
      first =
        mock_test(
          [%{"type" => "header", "field" => "X-Token", "operator" => "equals", "value" => "a"}],
          %{"name" => "first", "priority" => 1, "enabled" => false}
        )

      second =
        mock_test(
          [%{"type" => "header", "field" => "X-Token", "operator" => "equals", "value" => "b"}],
          %{"name" => "second", "priority" => 2}
        )

      request = base_request(%{headers: %{"host" => "example.com", "X-Token" => "a"}})

      # Neither can serve: first is disabled, second requires a different value
      assert_parity([first, second], [{request, false}])
    end

    defp url, do: "https://example.com/api/users"
  end

  # ---------------------------------------------------------------------------
  # spies + cross-type ordering data
  # ---------------------------------------------------------------------------

  describe "spy module parity" do
    test "spy conditions behave like mock conditions" do
      spy = spy_test([%{"type" => "client_ip", "operator" => "equals", "value" => "10.0.0.1"}])
      compiled = compile_module([spy], :spy)

      assert compiled_match_id(compiled, :spy, base_request()) == spy["id"]
      assert compiled_match_id(compiled, :spy, base_request(%{client_ip: "9.9.9.9"})) == nil
    end

    test "mock and spy data carry comparable sort keys for cross-type ordering" do
      mock = mock_test([%{"type" => "method", "value" => "GET"}], %{"priority" => 50})
      spy = spy_test([%{"type" => "method", "value" => "GET"}], %{"priority" => 10})

      {mock_mod, mock_tenant} = compile_module([mock], :mock)
      {spy_mod, spy_tenant} = compile_module([spy], :spy)

      {:ok, mock_data, _} =
        TestsRuntime.match_against_module(mock_mod, :mock, mock_tenant, base_request())

      {:ok, spy_data, _} =
        TestsRuntime.match_against_module(spy_mod, :spy, spy_tenant, base_request())

      assert spy_data.sort_key < mock_data.sort_key
    end
  end

  # ---------------------------------------------------------------------------
  # has_tests_for_host?
  # ---------------------------------------------------------------------------

  describe "has_tests_for_host? soundness" do
    test "host-equals pinned tests produce exact clauses" do
      {mod, _} =
        compile_module(
          [mock_test([%{"type" => "host", "operator" => "equals", "value" => "example.com"}])],
          :mock
        )

      assert mod.has_tests_for_host?("example.com")
      refute mod.has_tests_for_host?("other.org")
    end

    test "non-equals host operators force true for every host" do
      {mod, _} =
        compile_module(
          [mock_test([%{"type" => "host", "operator" => "contains", "value" => "ample"}])],
          :mock
        )

      assert mod.has_tests_for_host?("totally-different.org")
    end

    test "url starts_with without a path does not falsely pin the host" do
      {mod, _} =
        compile_module(
          [
            mock_test([
              %{"type" => "url", "operator" => "starts_with", "pattern" => "https://example.com"}
            ])
          ],
          :mock
        )

      assert mod.has_tests_for_host?("example.com.evil.com")
    end

    test "url equals pins the host" do
      {mod, _} =
        compile_module(
          [
            mock_test([
              %{"type" => "url", "operator" => "equals", "pattern" => "https://example.com/x"}
            ])
          ],
          :mock
        )

      assert mod.has_tests_for_host?("example.com")
      refute mod.has_tests_for_host?("other.org")
    end
  end

  # ---------------------------------------------------------------------------
  # host_pattern (the test's own column, checked before the conditions)
  # ---------------------------------------------------------------------------

  describe "host_pattern parity" do
    @get [%{"type" => "method", "value" => "GET"}]

    defp hosted(host_pattern, conditions \\ @get),
      do: mock_test(conditions, %{"host_pattern" => host_pattern})

    defp at(host, overrides \\ %{}),
      do: base_request(Map.merge(%{host: host, headers: %{"host" => host}}, overrides))

    test "an exact host is proven by the head, case-insensitively" do
      assert_parity([hosted("api.example.com")], [
        {at("api.example.com"), true},
        {at("API.Example.com"), true},
        {at("example.com"), false},
        {at("api.example.com", %{method: "POST"}), false}
      ])
    end

    test "an exact host with a port is checked in the body against the request port" do
      assert_parity([hosted("api.example.com:8443")], [
        {at("api.example.com", %{port: 8443}), true},
        {at("api.example.com", %{port: 443}), false}
      ])
    end

    test "a suffix matches below it, never the apex" do
      assert_parity([hosted("*.example.com")], [
        {at("api.example.com"), true},
        {at("a.b.example.com"), true},
        {at("example.com"), false},
        {at("example.org"), false}
      ])
    end

    test "a glob and a regex are the pattern tier" do
      assert_parity([hosted("api-*.example.com")], [
        {at("api-eu.example.com"), true},
        {at("web.example.com"), false}
      ])

      assert_parity([hosted("^api\\d+\\.example\\.com$")], [
        {at("api42.example.com"), true},
        {at("apix.example.com"), false}
      ])
    end

    test "nil admits every host" do
      assert_parity([hosted(nil)], [
        {at("anything.example.net"), true},
        {at("anything.example.net", %{method: "PUT"}), false}
      ])
    end

    test "a host pattern narrows a test that a later one shares conditions with" do
      first = hosted("api.example.com") |> Map.put("priority", 1)
      second = hosted("*.example.com") |> Map.put("priority", 2)

      assert_parity([first, second], [
        {at("api.example.com"), true},
        {at("web.example.com"), true},
        {at("example.org"), false}
      ])

      {mod, tenant} = compile_module([first, second], :mock)
      assert compiled_match_id({mod, tenant}, :mock, at("web.example.com")) == second["id"]
    end

    test "has_tests_for_host? follows the tiers" do
      {mod, _} =
        compile_module(
          [hosted("api.example.com:8443"), hosted("*.internal.example"), hosted("web-*.ms.com")],
          :mock
        )

      assert mod.has_tests_for_host?("API.example.com")
      assert mod.has_tests_for_host?("db.internal.example")
      assert mod.has_tests_for_host?("web-01.ms.com")
      refute mod.has_tests_for_host?("internal.example")
      refute mod.has_tests_for_host?("other.org")
    end

    test "has_tests_for_host? reads a wildcard host condition of a test without the column" do
      {mod, _} =
        compile_module(
          [
            mock_test([
              %{"type" => "host", "operator" => "matches", "pattern" => "*.example.com"}
            ])
          ],
          :mock
        )

      assert mod.has_tests_for_host?("api.example.com")
      refute mod.has_tests_for_host?("example.org")
    end

    test "any test without a host makes every host a candidate" do
      {mod, _} = compile_module([hosted("api.example.com"), hosted(nil)], :mock)
      assert mod.has_tests_for_host?("other.org")
    end
  end
end
