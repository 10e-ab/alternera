defmodule Alternera.Matching.VocabularyTest do
  @moduledoc """
  The condition vocabulary and the evaluation rules of `Alternera.Matching`
  (contracts/matching.md §1 and §2), against one fixture request.

  Before 044 the same condition map meant different things depending on
  which engine read it. `Pipelines.Matcher` answered an unknown type `true`,
  honoured `negate`, tolerated a missing leading `/` on a path, read
  `headers` and downcased hosts; `Testing.ConditionEvaluator` answered an
  unknown type `false`, ignored `negate`, compared paths with `==`, read only
  `header`, compared `host equals` case-sensitively and let `url` conditions
  bypass `canonical_operator/2`, so `matches` fell through to equality. Each
  test below pins the single answer the contract chose for one row.

  Pure: no database, no processes.
  """

  use ExUnit.Case, async: true

  alias Alternera.Matching

  # The pipeline-request map both codecs build; same shape as
  # `base_request/1` in compiled_pipelines_parity_test.exs.
  defp base_request(overrides \\ %{}) do
    Map.merge(
      %{
        method: "GET",
        path: "/api/users",
        host: "example.com",
        headers: %{"host" => "example.com", "x-token" => "secret"},
        query_string: "a=1&b=2",
        scheme: "https",
        port: 443,
        client_ip: "10.0.0.1",
        body: nil
      },
      overrides
    )
  end

  defp matches?(condition, request), do: Matching.evaluate(condition, request)

  # Both entry points must agree on a single condition.
  defp assert_both(condition, request, expected) do
    assert Matching.evaluate(condition, request) == expected,
           "evaluate/2 gave #{!expected} for #{inspect(condition)}"

    assert Matching.all?([condition], request, []) == expected,
           "all?/3 gave #{!expected} for #{inspect(condition)}"
  end

  # ---------------------------------------------------------------------------
  # §1 vocabulary
  # ---------------------------------------------------------------------------

  describe "types" do
    # §1: the type list and the body subset.
    test "types/0 lists every condition type" do
      assert Enum.sort(Matching.types()) ==
               Enum.sort([
                 "method",
                 "path",
                 "url",
                 "host",
                 "header",
                 "query",
                 "protocol",
                 "port",
                 "client_ip",
                 "client",
                 "client_group",
                 "client_scope",
                 "key_exchange",
                 "boolean",
                 "request_body",
                 "request_body_json",
                 "request_body_xml"
               ])
    end

    # §1: body_types/0 is the last three.
    test "body_types/0 lists the three body types" do
      assert Enum.sort(Matching.body_types()) ==
               ["request_body", "request_body_json", "request_body_xml"]
    end
  end

  describe "every type evaluates" do
    # §1: one matching and one non-matching request per type.
    test "method" do
      assert_both(%{"type" => "method", "value" => "GET"}, base_request(), true)
      assert_both(%{"type" => "method", "value" => "GET"}, base_request(%{method: "POST"}), false)
    end

    test "path" do
      c = %{"type" => "path", "operator" => "equals", "pattern" => "/api/users"}
      assert_both(c, base_request(), true)
      assert_both(c, base_request(%{path: "/other"}), false)
    end

    test "url" do
      c = %{
        "type" => "url",
        "operator" => "equals",
        "pattern" => "https://example.com/api/users?a=1&b=2"
      }

      assert_both(c, base_request(), true)
      assert_both(c, base_request(%{query_string: "a=9"}), false)
    end

    test "host" do
      c = %{"type" => "host", "operator" => "equals", "value" => "example.com"}
      assert_both(c, base_request(), true)

      assert_both(
        c,
        base_request(%{host: "other.org", headers: %{"host" => "other.org"}}),
        false
      )
    end

    test "header" do
      c = %{"type" => "header", "field" => "x-token", "operator" => "equals", "value" => "secret"}
      assert_both(c, base_request(), true)

      assert_both(
        c,
        base_request(%{headers: %{"host" => "example.com", "x-token" => "wrong"}}),
        false
      )
    end

    test "query" do
      c = %{"type" => "query", "name" => "a", "operator" => "equals", "value" => "1"}
      assert_both(c, base_request(), true)
      assert_both(c, base_request(%{query_string: "a=2"}), false)
    end

    test "protocol" do
      c = %{"type" => "protocol", "value" => "https"}
      assert_both(c, base_request(), true)
      assert_both(c, base_request(%{scheme: "http", port: 80}), false)
    end

    test "port" do
      assert_both(%{"type" => "port", "value" => 443}, base_request(), true)
      assert_both(%{"type" => "port", "value" => "443"}, base_request(), true)
      assert_both(%{"type" => "port", "value" => 443}, base_request(%{port: 8443}), false)
    end

    test "client_ip" do
      c = %{"type" => "client_ip", "operator" => "equals", "value" => "10.0.0.1"}
      assert_both(c, base_request(), true)
      assert_both(c, base_request(%{client_ip: "9.9.9.9"}), false)
    end

    test "client" do
      user = "5b0c3a1e-4a3f-4c1d-9d59-2b7f6f0f1a11"
      c = %{"type" => "client", "value" => user}
      assert_both(c, base_request(%{auth_info: %{client_id: user}}), true)
      assert_both(c, base_request(), false)
    end

    test "client_group" do
      c = %{"type" => "client_group", "value" => "partners"}
      assert_both(c, base_request(%{auth_info: %{groups: ["ops", "partners"]}}), true)
      assert_both(c, base_request(), false)
    end

    test "client_scope" do
      c = %{"type" => "client_scope", "value" => "orders:write"}
      assert_both(c, base_request(%{auth_info: %{scopes: ["orders:read", "orders:write"]}}), true)
      assert_both(c, base_request(%{auth_info: %{scopes: ["Orders:Write"]}}), false)
      assert_both(c, base_request(), false)
    end

    test "boolean" do
      c = %{"type" => "boolean", "field" => "ssl", "value" => true}
      assert_both(c, base_request(), true)
      assert_both(c, base_request(%{scheme: "http", port: 80}), false)
    end

    test "request_body" do
      c = %{"type" => "request_body", "operator" => "contains", "value" => "needle"}
      assert_both(c, base_request(%{method: "POST", body: "a needle"}), true)
      assert_both(c, base_request(%{method: "POST", body: "hay"}), false)
    end

    test "request_body_json" do
      c = %{
        "type" => "request_body_json",
        "json_path" => "$.user.name",
        "expected_value" => "alice"
      }

      assert_both(c, base_request(%{body: ~s({"user":{"name":"alice"}})}), true)
      assert_both(c, base_request(%{body: ~s({"user":{"name":"bob"}})}), false)
    end

    test "request_body_xml" do
      c = %{"type" => "request_body_xml", "xpath" => "//user", "expected_value" => "alice"}
      assert_both(c, base_request(%{body: "<root><user>alice</user></root>"}), true)
      assert_both(c, base_request(%{body: "<root><user>bob</user></root>"}), false)
    end
  end

  describe "operator spelling" do
    # §1: the operator is also read from the legacy "comparison" key.
    test "legacy comparison key is read as the operator" do
      c = %{"type" => "path", "comparison" => "starts_with", "pattern" => "/api"}
      assert_both(c, base_request(), true)
      assert_both(c, base_request(%{path: "/other"}), false)
    end

    # §2 "url operator": canonical_operator/2 maps url `matches` to wildcard;
    # host/path keep wildcard, header/query keep regex.
    test "canonical_operator/2" do
      assert Matching.canonical_operator("url", "matches") == "wildcard"
      assert Matching.canonical_operator("host", "matches") == "wildcard"
      assert Matching.canonical_operator("path", "matches") == "wildcard"
      assert Matching.canonical_operator("header", "matches") == "regex"
      assert Matching.canonical_operator("query", "matches") == "regex"
      assert Matching.canonical_operator("path", "equals") == "equals"
    end
  end

  describe "header and query names" do
    # §1: header name precedence pattern, name, key, field.
    test "every header name key is read" do
      for key <- ["pattern", "name", "key", "field"] do
        c = %{"type" => "header", key => "X-Token", "operator" => "equals", "value" => "secret"}
        assert_both(c, base_request(), true)
      end
    end

    # §1: query name precedence pattern, name, field (pipelines never read
    # "field" before; tests read nothing but "field" and "name").
    test "every query name key is read" do
      for key <- ["pattern", "name", "field"] do
        c = %{"type" => "query", key => "b", "operator" => "equals", "value" => "2"}
        assert_both(c, base_request(), true)
        assert_both(c, base_request(%{query_string: "b=3"}), false)
      end
    end
  end

  describe "conditions/1" do
    # §1: accepts a list or the tests' index-keyed map and returns the enabled list.
    test "accepts both shapes and drops disabled conditions" do
      on = %{"type" => "method", "value" => "GET"}
      off = %{"type" => "path", "pattern" => "/nope", "enabled" => false}

      assert Matching.conditions([on, off]) == [on]
      assert Matching.conditions(%{"0" => on, "1" => off}) == [on]
    end
  end

  # ---------------------------------------------------------------------------
  # §2 decision table, one describe per row
  # ---------------------------------------------------------------------------

  describe "unknown type" do
    # §2 "unknown type": false (pipelines answered true).
    test "an unknown type never matches" do
      assert_both(%{"type" => "quantum", "value" => "?"}, base_request(), false)
    end

    # §1 "type required; unknown ⇒ false": a condition without a type is unknown.
    test "a condition without a type never matches" do
      assert_both(%{"value" => "?"}, base_request(), false)
    end

    # §2: one unknown condition fails the whole set.
    test "an unknown condition fails all?/3 beside a matching one" do
      refute Matching.all?(
               [%{"type" => "method", "value" => "GET"}, %{"type" => "quantum"}],
               base_request(),
               []
             )
    end
  end

  describe "scheme" do
    # A `scheme` condition, which the pipelines list labels and stored
    # pipelines may carry, is read as `protocol` rather than as unknown.
    test "matches the request's scheme, as protocol does" do
      assert_both(
        %{"type" => "scheme", "value" => "https"},
        %{base_request() | scheme: "https"},
        true
      )

      assert_both(
        %{"type" => "scheme", "value" => "HTTP"},
        %{base_request() | scheme: "http"},
        true
      )

      assert_both(
        %{"type" => "scheme", "value" => "https"},
        %{base_request() | scheme: "http"},
        false
      )
    end
  end

  describe "legacy pipeline condition types" do
    # Types the pipelines list still labels and stored pipelines may carry.
    # Pipelines answered them `true`; each is read as the header or query
    # condition it names.
    defp with_headers(headers),
      do: base_request(%{headers: Map.merge(%{"host" => "example.com"}, headers)})

    test "header_exists and header_equals" do
      req = with_headers(%{"x-token" => "secret"})
      assert_both(%{"type" => "header_exists", "value" => "X-Token"}, req, true)
      assert_both(%{"type" => "header_exists", "value" => "x-missing"}, req, false)

      assert_both(
        %{"type" => "header_equals", "name" => "x-token", "value" => "secret"},
        req,
        true
      )

      assert_both(
        %{"type" => "header_equals", "name" => "x-token", "value" => "other"},
        req,
        false
      )
    end

    test "query_param_exists" do
      assert_both(%{"type" => "query_param_exists", "value" => "a"}, base_request(), true)
      assert_both(%{"type" => "query_param_exists", "value" => "z"}, base_request(), false)
    end

    test "user_agent is a regex on the user-agent header by default" do
      req = with_headers(%{"user-agent" => "curl/8.4.0"})
      assert_both(%{"type" => "user_agent", "pattern" => "^curl/"}, req, true)
      assert_both(%{"type" => "user_agent", "value" => "^wget/"}, req, false)

      assert_both(
        %{"type" => "user_agent", "operator" => "contains", "value" => "curl"},
        req,
        true
      )
    end

    test "content_type compares the content-type header, = meaning equals" do
      req = with_headers(%{"content-type" => "application/json"})
      assert_both(%{"type" => "content_type", "value" => "application/json"}, req, true)

      assert_both(
        %{"type" => "content_type", "operator" => "=", "value" => "text/plain"},
        req,
        false
      )

      assert_both(
        %{"type" => "content_type", "operator" => "contains", "value" => "json"},
        req,
        true
      )
    end

    test "negate carries over" do
      req = with_headers(%{"x-token" => "secret"})

      assert_both(
        %{"type" => "header_exists", "value" => "x-token", "negate" => true},
        req,
        false
      )
    end
  end

  describe "negate" do
    # §2 "negate": honoured everywhere (tests ignored it).
    test "true inverts" do
      c = %{"type" => "path", "operator" => "equals", "pattern" => "/api/users", "negate" => true}
      assert_both(c, base_request(), false)
      assert_both(c, base_request(%{path: "/other"}), true)
    end

    # §1: "true" as a string inverts too.
    test "the string \"true\" inverts" do
      c = %{"type" => "method", "value" => "GET", "negate" => "true"}
      assert_both(c, base_request(), false)
      assert_both(c, base_request(%{method: "POST"}), true)
    end

    # §1: false is the plain condition.
    test "false does not invert" do
      c = %{"type" => "method", "value" => "GET", "negate" => false}
      assert_both(c, base_request(), true)
    end

    # §2: negate on a tests-shaped header condition.
    test "negated header" do
      c = %{"type" => "header", "field" => "x-token", "value" => "secret", "negate" => true}
      assert_both(c, base_request(), false)

      assert_both(
        c,
        base_request(%{headers: %{"host" => "example.com", "x-token" => "other"}}),
        true
      )
    end
  end

  describe "path leading slash" do
    # §2 "path equals / starts_with": leading / tolerated (tests compared with ==).
    test "equals without a leading slash matches the slashed path" do
      c = %{"type" => "path", "operator" => "equals", "pattern" => "api/users"}
      assert_both(c, base_request(), true)
      assert_both(c, base_request(%{path: "/api/other"}), false)
    end

    test "equals with a leading slash still matches" do
      c = %{"type" => "path", "operator" => "equals", "pattern" => "/api/users"}
      assert_both(c, base_request(), true)
    end

    test "starts_with without a leading slash" do
      c = %{"type" => "path", "operator" => "starts_with", "pattern" => "api"}
      assert_both(c, base_request(), true)
      assert_both(c, base_request(%{path: "/other"}), false)
    end

    test "starts_with with a leading slash" do
      c = %{"type" => "path", "operator" => "starts_with", "pattern" => "/api"}
      assert_both(c, base_request(), true)
      assert_both(c, base_request(%{path: "/other"}), false)
    end
  end

  describe "path query string" do
    test "equals ignores a query written on the pattern" do
      c = %{"type" => "path", "operator" => "equals", "pattern" => "/api/users?a=9"}
      assert_both(c, base_request(), true)
      assert_both(c, base_request(%{query_string: nil}), true)
      assert_both(c, base_request(%{path: "/api/other"}), false)
    end

    test "equals_with_query compares the query string as sent" do
      c = %{
        "type" => "path",
        "operator" => "equals_with_query",
        "pattern" => "/api/users?a=1&b=2"
      }

      assert_both(c, base_request(), true)
      assert_both(c, base_request(%{query_string: "b=2&a=1"}), false)
      assert_both(c, base_request(%{query_string: "a=1"}), false)
      assert_both(c, base_request(%{query_string: nil}), false)
      assert_both(c, base_request(%{path: "/api/other"}), false)
    end

    test "equals_with_query without a ? asks for no query string" do
      c = %{"type" => "path", "operator" => "equals_with_query", "pattern" => "api/users"}
      assert_both(c, base_request(%{query_string: nil}), true)
      assert_both(c, base_request(%{query_string: ""}), true)
      assert_both(c, base_request(), false)
    end

    test "equals_with_query reports the path with its query" do
      c = %{
        "type" => "path",
        "operator" => "equals_with_query",
        "pattern" => "/api/users?a=1&b=2"
      }

      assert {:match, %{path: %{actual: "/api/users?a=1&b=2", operator: "equals_with_query"}}} =
               Matching.Conditions.evaluate(c, base_request())
    end
  end

  describe "header and headers" do
    # §2 "header / headers": both read.
    test "both type spellings evaluate the same" do
      for type <- ["header", "headers"] do
        c = %{"type" => type, "field" => "x-token", "operator" => "equals", "value" => "secret"}
        assert_both(c, base_request(), true)

        assert_both(
          c,
          base_request(%{headers: %{"host" => "example.com", "x-token" => "wrong"}}),
          false
        )
      end
    end
  end

  describe "url matches" do
    # §2 "url operator": goes through canonical_operator/2, matches ⇒ wildcard.
    # As a regex this pattern cannot match (".com" must follow "https:/*"),
    # as a wildcard it does.
    test "matches is a wildcard" do
      c = %{"type" => "url", "operator" => "matches", "pattern" => "https://*.com/api/*"}
      assert_both(c, base_request(), true)

      assert_both(
        c,
        base_request(%{host: "example.org", headers: %{"host" => "example.org"}}),
        false
      )
    end
  end

  describe "host equals" do
    # §2 "host equals": case-insensitive (tests were case-sensitive).
    test "an upper-case value matches a lower-case host" do
      c = %{"type" => "host", "operator" => "equals", "value" => "EXAMPLE.com"}
      assert_both(c, base_request(), true)
    end

    test "a lower-case value matches an upper-case host" do
      c = %{"type" => "host", "operator" => "equals", "value" => "example.com"}

      assert_both(
        c,
        base_request(%{host: "Example.COM", headers: %{"host" => "Example.COM"}}),
        true
      )
    end

    test "a different host still fails" do
      c = %{"type" => "host", "operator" => "equals", "value" => "EXAMPLE.com"}

      assert_both(
        c,
        base_request(%{host: "other.org", headers: %{"host" => "other.org"}}),
        false
      )
    end
  end

  describe "method" do
    # §2 "method": value or list, case-insensitive, operator ignored.
    test "single value is case-insensitive" do
      assert_both(%{"type" => "method", "value" => "get"}, base_request(), true)
    end

    test "list of values" do
      c = %{"type" => "method", "value" => ["post", "GET"]}
      assert_both(c, base_request(), true)
      assert_both(c, base_request(%{method: "PUT"}), false)
    end

    test "the operator is ignored" do
      assert_both(
        %{"type" => "method", "operator" => "regex", "value" => "get"},
        base_request(),
        true
      )

      assert_both(
        %{"type" => "method", "operator" => "contains", "value" => "GE"},
        base_request(),
        false
      )
    end
  end

  describe "empty header value" do
    # §2 "header equals with empty value": header present.
    test "an empty value checks presence" do
      c = %{"type" => "header", "field" => "x-token", "operator" => "equals", "value" => ""}
      assert_both(c, base_request(), true)

      assert_both(
        c,
        base_request(%{headers: %{"host" => "example.com", "x-token" => ""}}),
        true
      )

      assert_both(c, base_request(%{headers: %{"host" => "example.com"}}), false)
    end
  end

  describe "empty query value" do
    # §2 "query equals with empty value": parameter present.
    test "an empty value checks presence" do
      c = %{"type" => "query", "field" => "b", "operator" => "equals", "value" => ""}
      assert_both(c, base_request(), true)
      assert_both(c, base_request(%{query_string: "a=1&b="}), true)
      assert_both(c, base_request(%{query_string: "a=1"}), false)
    end
  end

  describe "body markers" do
    # §2 "body types under body_match": the whole condition is answered by the
    # marker, before negate.
    @body_contains %{"type" => "request_body", "operator" => "contains", "value" => "needle"}

    test ":assumed answers true without the body" do
      assert_both(@body_contains, base_request(%{body: <<>>, body_match: :assumed}), true)
    end

    test ":unavailable answers false even with a matching body" do
      assert_both(
        @body_contains,
        base_request(%{body: "a needle", body_match: :unavailable}),
        false
      )
    end

    test "negate does not invert the marker's answer" do
      negated = Map.put(@body_contains, "negate", true)
      assert_both(negated, base_request(%{body: <<>>, body_match: :assumed}), true)
      assert_both(negated, base_request(%{body: "hay", body_match: :unavailable}), false)
    end

    test "every body type follows the marker" do
      for type <- Matching.body_types() do
        c = %{"type" => type, "json_path" => "$.x", "xpath" => "//x", "value" => "x"}
        assert_both(c, base_request(%{body: <<>>, body_match: :assumed}), true)
        assert_both(c, base_request(%{body: <<>>, body_match: :unavailable}), false)
      end
    end

    test "a non-body condition ignores the marker" do
      c = %{"type" => "path", "operator" => "equals", "pattern" => "/other"}
      assert_both(c, base_request(%{body_match: :assumed}), false)
    end
  end

  describe "variables" do
    # §2 "{{VAR}}": substituted from opts[:variables]; absent map ⇒ literal.
    @var_path %{"type" => "path", "operator" => "equals", "pattern" => "/{{SEG}}/users"}

    test "substituted when variables are given" do
      assert Matching.all?([@var_path], base_request(), variables: %{"SEG" => "api"})
      refute Matching.all?([@var_path], base_request(), variables: %{"SEG" => "web"})
    end

    test "literal without variables" do
      refute Matching.all?([@var_path], base_request(), [])
      refute matches?(@var_path, base_request())

      literal = base_request(%{path: "/{{SEG}}/users"})
      assert Matching.all?([@var_path], literal, [])
      assert matches?(@var_path, literal)
    end

    test "value and expected_value are substituted too" do
      header = %{"type" => "header", "field" => "x-token", "value" => "{{TOKEN}}"}

      json = %{
        "type" => "request_body_json",
        "json_path" => "$.name",
        "expected_value" => "{{NAME}}"
      }

      request = base_request(%{body: ~s({"name":"alice"})})
      variables = %{"TOKEN" => "secret", "NAME" => "alice"}

      assert Matching.all?([header, json], request, variables: variables)
      refute Matching.all?([header, json], request, [])
    end
  end

  # ---------------------------------------------------------------------------
  # all?/3 and evaluate_with_details/3
  # ---------------------------------------------------------------------------

  describe "all?/3" do
    # §1 "enabled": false drops the condition; both storage shapes accepted.
    test "a disabled failing condition is ignored, in a list or an index-keyed map" do
      ok = %{"type" => "method", "value" => "GET"}
      off = %{"type" => "client_ip", "value" => "1.2.3.4", "enabled" => false}

      assert Matching.all?([ok, off], base_request(), [])
      assert Matching.all?(%{"0" => ok, "1" => off}, base_request(), [])
    end

    # §2: every enabled condition must hold.
    test "one failing condition fails the set" do
      refute Matching.all?(
               %{
                 "0" => %{"type" => "method", "value" => "GET"},
                 "1" => %{"type" => "client_ip", "value" => "1.2.3.4"}
               },
               base_request(),
               []
             )
    end
  end

  describe "evaluate_with_details/3" do
    # §2: {:match, details} | {:no_match, details}.
    test "returns the match tag and a details map" do
      conditions = [%{"type" => "path", "operator" => "equals", "pattern" => "/api/users"}]

      assert {:match, details} = Matching.evaluate_with_details(conditions, base_request(), %{})
      assert is_map(details)

      assert {:no_match, details} =
               Matching.evaluate_with_details(conditions, base_request(%{path: "/x"}), %{})

      assert is_map(details)
    end

    # §2: variables are the third argument.
    test "substitutes the given variables" do
      conditions = [@var_path]

      assert {:match, _} =
               Matching.evaluate_with_details(conditions, base_request(), %{"SEG" => "api"})

      assert {:no_match, _} = Matching.evaluate_with_details(conditions, base_request(), %{})
    end
  end

  describe "semantics_version/0" do
    # §5: a positive integer.
    test "is a positive integer" do
      assert is_integer(Matching.semantics_version())
      assert Matching.semantics_version() >= 1
    end
  end
end
