defmodule AlterneraProxy.Pipelines.CompiledPipelinesParityTest do
  @moduledoc """
  Semantic-parity regression net for compiled pipeline matching.

  Every condition type × operator the interpreted matcher
  (`AlterneraProxy.Pipelines.Matcher`) supports is compiled via
  `Pipelines.Compiler` and the compiled module's cascade result (matched pipeline ids
  AND the transformed request) is asserted equal to interpreted evaluation
  (`Pipelines.Evaluator.evaluate/4` with `compiled_version_override: 0`) — in both the
  matching and the non-matching direction.

  Since 044 both engines evaluate conditions through `AlterneraProxy.Matching`
  (contracts/matching.md §2). Before that the pipelines matcher had rules of
  its own: an unknown condition type matched, a `host` condition was an
  unknown type and so matched every host, and a query condition never read
  its name from `"field"`. The blocks marked with a contract row pin the
  answer that replaced each of those.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.HostPattern.Index
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Sections

  setup do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Harness
  # ---------------------------------------------------------------------------

  # A pipeline as the compiler takes it. Tests state a pipeline's transformations
  # and overrides the old way (`request_transformations`, `metadata`) or as one
  # flat `steps` list; the sections are derived from them as the migration
  # derives them (split by direction, every step `continue`), and Before,
  # Implementation and After from those as the migration makes them
  # (`Flow.from_legacy/2`): `continue` true makes the Implementation a
  # Continue, false an Upstream.
  defp pipeline(attrs) do
    base =
      Map.merge(
        %{
          "id" => Ecto.UUID.generate(),
          "name" => "parity pipeline",
          "enabled" => true,
          "priority" => 100,
          "continue" => false,
          "host_pattern" => "*",
          "conditions" => []
        },
        attrs
      )

    steps =
      PipelineFactory.steps_from(%{
        request_transformations: base["request_transformations"],
        response_transformations: base["response_transformations"],
        metadata: base["metadata"]
      })

    sections = Sections.split_flat(base["steps"] || steps, continue: true)

    legacy =
      base
      |> Map.drop(["request_transformations", "response_transformations", "metadata", "steps"])
      |> Map.merge(Map.take(sections, ["on_receive", "on_send"]))

    legacy
    |> Map.drop(["on_receive", "on_send", "continue"])
    |> Map.merge(Flow.from_legacy(legacy, true))
  end

  # The struct-like shape interpreted evaluation consumes.
  defp pipeline_struct(pipeline) do
    %{
      id: pipeline["id"],
      name: pipeline["name"],
      priority: pipeline["priority"] || 100,
      host_pattern: pipeline["host_pattern"],
      conditions: pipeline["conditions"] || [],
      before: pipeline["before"] || [],
      implementation: pipeline["implementation"] || [],
      after: pipeline["after"] || [],
      on_error: pipeline["on_error"] || []
    }
  end

  @tenant "00000000-0000-0000-0000-000000000000"

  defp interpreted(pipelines, request) do
    structs =
      pipelines
      |> Enum.filter(&(&1["enabled"] != false))
      |> Enum.map(&pipeline_struct/1)

    {:ok, tracked_request, applied} =
      Pipelines.Evaluator.evaluate(request, @tenant, structs, compiled_version_override: 0)

    {tracked_request, Enum.map(applied, & &1.id)}
  end

  defp compiled(pipelines, request) do
    tenant = Ecto.UUID.generate()
    {:ok, result} = Pipelines.Compiler.compile_pipelines(tenant, pipelines, version: 1)

    case result.module_name.evaluate_cascade(request) do
      nil -> {request, []}
      {transformed, matched} -> {transformed, Enum.map(matched, & &1.id)}
    end
  end

  @compared_keys [:path, :host, :port, :scheme, :url, :query_string, :headers, :method]

  defp assert_parity(pipelines, request_expectations) do
    for {request, expected_ids} <- request_expectations do
      {i_request, i_ids} = interpreted(pipelines, request)
      {c_request, c_ids} = compiled(pipelines, request)

      assert c_ids == i_ids,
             "matched pipelines diverged for #{inspect(request)}: " <>
               "compiled=#{inspect(c_ids)} interpreted=#{inspect(i_ids)}"

      for key <- @compared_keys do
        assert Map.get(c_request, key) == Map.get(i_request, key),
               "transformed request field #{key} diverged: " <>
                 "compiled=#{inspect(Map.get(c_request, key))} " <>
                 "interpreted=#{inspect(Map.get(i_request, key))}"
      end

      case expected_ids do
        :match -> assert i_ids != [], "expected a match for #{inspect(request)}"
        :no_match -> assert i_ids == [], "expected no match for #{inspect(request)}"
        ids when is_list(ids) -> assert i_ids == ids
      end
    end
  end

  # Single-pipeline convenience: matching + non-matching request.
  defp condition_parity(condition, matching_request, non_matching_request) do
    pipelines = [pipeline(%{"conditions" => [condition]})]

    assert_parity(pipelines, [
      {matching_request, :match},
      {non_matching_request, :no_match}
    ])
  end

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

  # ---------------------------------------------------------------------------
  # host_pattern
  # ---------------------------------------------------------------------------

  describe "host_pattern parity" do
    test "exact pattern is case-insensitive" do
      pipelines = [pipeline(%{"host_pattern" => "EXAMPLE.com"})]

      assert_parity(pipelines, [
        {base_request(), :match},
        {base_request(%{host: "other.org", headers: %{"host" => "other.org"}}), :no_match}
      ])
    end

    test "wildcard subdomain pattern" do
      pipelines = [pipeline(%{"host_pattern" => "*.example.com"})]

      assert_parity(pipelines, [
        {base_request(%{host: "api.example.com", headers: %{"host" => "api.example.com"}}),
         :match},
        {base_request(), :no_match}
      ])
    end

    # A regex is not a pipeline host (refused on write); a stored one
    # matches nothing in either mode.
    test "a regex pattern never matches" do
      pipelines = [pipeline(%{"host_pattern" => "^api\\..*"})]

      assert_parity(pipelines, [
        {base_request(%{host: "api.example.com", headers: %{"host" => "api.example.com"}}),
         :no_match},
        {base_request(), :no_match}
      ])
    end

    # The port is a Port condition; a stored `host:port` matches nothing.
    test "a port-qualified pattern never matches" do
      pipelines = [pipeline(%{"host_pattern" => "example.com:8443"})]

      assert_parity(pipelines, [
        {base_request(%{port: 8443}), :no_match},
        {base_request(), :no_match}
      ])
    end

    test "a Port condition beside the host checks the request port" do
      pipelines = [
        pipeline(%{"host_pattern" => "example.com", "conditions" => [port_condition(8443)]})
      ]

      assert_parity(pipelines, [
        {base_request(%{port: 8443}), :match},
        {base_request(), :no_match}
      ])
    end

    test "nil host_pattern never matches" do
      pipelines = [pipeline(%{"host_pattern" => nil})]
      assert_parity(pipelines, [{base_request(), :no_match}])
    end

    # The dhost slot is normalised with HostPattern.normalize/1, as the
    # interpreted matcher normalises the request host: a trailing dot on the
    # request host matches in both modes.
    test "a trailing-dot request host matches an exact pattern" do
      pipelines = [pipeline(%{"host_pattern" => "api.example.com"})]

      assert_parity(pipelines, [
        {trailing_dot_request(), :match},
        {base_request(), :no_match}
      ])
    end

    test "a trailing-dot request host matches a suffix pattern" do
      pipelines = [pipeline(%{"host_pattern" => "*.example.com"})]

      assert_parity(pipelines, [
        {trailing_dot_request(), :match},
        {base_request(%{host: "example.com.", headers: %{"host" => "example.com."}}), :no_match}
      ])
    end

    test "a trailing-dot request host matches a host with a Port condition on that port" do
      pipelines = [
        pipeline(%{"host_pattern" => "api.example.com", "conditions" => [port_condition(8443)]})
      ]

      assert_parity(pipelines, [
        {trailing_dot_request(%{port: 8443}), :match},
        {trailing_dot_request(), :no_match}
      ])
    end

    test "an unparseable host pattern never matches" do
      pipelines = [pipeline(%{"host_pattern" => "ex ample..com"})]
      assert_parity(pipelines, [{base_request(), :no_match}])
    end
  end

  defp port_condition(port), do: %{"type" => "port", "operator" => "equals", "value" => port}

  defp trailing_dot_request(overrides \\ %{}) do
    base_request(
      Map.merge(
        %{host: "api.example.com.", headers: %{"host" => "api.example.com."}},
        overrides
      )
    )
  end

  # ---------------------------------------------------------------------------
  # conditions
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

    # The compiled module answers the standard upper-case methods by a
    # clause and upcases everything else, as the interpreted matcher does.
    test "a request method outside the upper-case standard set" do
      pipelines = [pipeline(%{"conditions" => [%{"type" => "method", "value" => "GET"}]})]

      assert_parity(pipelines, [
        {base_request(%{method: "get"}), :match},
        {base_request(%{method: "Get"}), :match},
        {base_request(%{method: :get}), :match},
        {base_request(%{method: "PROPFIND"}), :no_match},
        {base_request(%{method: nil}), :no_match}
      ])

      pipelines = [pipeline(%{"conditions" => [%{"type" => "method", "value" => "propfind"}]})]

      assert_parity(pipelines, [
        {base_request(%{method: "PROPFIND"}), :match},
        {base_request(%{method: "propfind"}), :match},
        {base_request(), :no_match}
      ])
    end
  end

  describe "path condition parity" do
    test "any number of leading slashes, or none" do
      pipelines = [
        pipeline(%{
          "conditions" => [%{"type" => "path", "operator" => "equals", "pattern" => "api/users"}]
        })
      ]

      assert_parity(pipelines, [
        {base_request(%{path: "api/users"}), :match},
        {base_request(%{path: "///api/users"}), :match},
        {base_request(%{path: nil}), :no_match},
        {base_request(%{path: "/"}), :no_match}
      ])
    end

    test "equals normalizes leading slashes (pipelines-specific behavior)" do
      condition_parity(
        %{"type" => "path", "operator" => "equals", "pattern" => "api/users"},
        base_request(),
        base_request(%{path: "/api/other"})
      )
    end

    test "starts_with with slash normalization" do
      condition_parity(
        %{"type" => "path", "operator" => "starts_with", "pattern" => "api"},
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

    test "regex is case-sensitive (RegexCache without flags)" do
      condition_parity(
        %{"type" => "path", "operator" => "regex", "pattern" => "^/api/[a-z]+$"},
        base_request(),
        base_request(%{path: "/API/users"})
      )
    end

    test "matches operator (wildcard/regex hybrid)" do
      condition_parity(
        %{"type" => "path", "operator" => "matches", "pattern" => "/api/*"},
        base_request(),
        base_request(%{path: "/other/users"})
      )
    end

    test "ends_with is unsupported and falls back to path equality" do
      pipelines = [
        pipeline(%{
          "conditions" => [
            %{"type" => "path", "operator" => "ends_with", "pattern" => "/users"}
          ]
        })
      ]

      # a true suffix does not equal the whole path — must not match
      assert_parity(pipelines, [{base_request(), :no_match}])
    end

    test "pattern via value key" do
      condition_parity(
        %{"type" => "path", "operator" => "equals", "value" => "/api/users"},
        base_request(),
        base_request(%{path: "/api/other"})
      )
    end
  end

  describe "header condition parity" do
    test "exists" do
      condition_parity(
        %{"type" => "header", "operator" => "exists", "field" => "x-token"},
        base_request(),
        base_request(%{headers: %{"host" => "example.com"}})
      )
    end

    test "editor-shaped presence check: pattern key, exists operator" do
      condition_parity(
        %{"type" => "headers", "pattern" => "X-Token", "operator" => "exists"},
        base_request(),
        base_request(%{headers: %{"host" => "example.com"}})
      )
    end

    test "a name with an empty value checks presence" do
      # The shape the pipeline editor saved before it wrote an explicit operator:
      # an empty value is no value, so a header with an empty value still
      # counts as present and only an absent header fails the condition.
      pipelines = [
        pipeline(%{
          "conditions" => [
            %{"type" => "headers", "name" => "", "pattern" => "x-token", "value" => ""}
          ]
        })
      ]

      assert_parity(pipelines, [
        {base_request(), :match},
        {base_request(%{headers: %{"host" => "example.com", "x-token" => ""}}), :match},
        {base_request(%{headers: %{"host" => "example.com"}}), :no_match}
      ])
    end

    test "contains_key puts the header name in value" do
      condition_parity(
        %{"type" => "headers", "operator" => "contains_key", "value" => "x-token"},
        base_request(),
        base_request(%{headers: %{"host" => "example.com"}})
      )
    end

    test "equals" do
      condition_parity(
        %{"type" => "header", "operator" => "equals", "field" => "x-token", "value" => "secret"},
        base_request(),
        base_request(%{headers: %{"host" => "example.com", "x-token" => "wrong"}})
      )
    end

    test "wildcard header name prefix" do
      condition_parity(
        %{"type" => "header", "operator" => "equals", "field" => "x-*", "value" => "secret"},
        base_request(),
        base_request(%{headers: %{"host" => "example.com"}})
      )
    end

    # 044 Matching: the operator applies, OR the old equality reading (the
    # DIVERGENCE in Matching.Conditions' header clause: tests applied
    # `contains`, pipelines compared for equality; the union is kept).
    test "contains operator matches a substring, and the full value still matches" do
      pipelines = [
        pipeline(%{
          "conditions" => [
            %{
              "type" => "header",
              "operator" => "contains",
              "field" => "x-token",
              "value" => "sec"
            }
          ]
        })
      ]

      # the substring matches, and so does the full value
      assert_parity(pipelines, [
        {base_request(), :match},
        {base_request(%{headers: %{"host" => "example.com", "x-token" => "other"}}), :no_match}
      ])

      pipelines_exact = [
        pipeline(%{
          "conditions" => [
            %{
              "type" => "header",
              "operator" => "contains",
              "field" => "x-token",
              "value" => "secret"
            }
          ]
        })
      ]

      assert_parity(pipelines_exact, [{base_request(), :match}])
    end

    test "headers plural type behaves like header" do
      condition_parity(
        %{"type" => "headers", "operator" => "equals", "field" => "x-token", "value" => "secret"},
        base_request(),
        base_request(%{headers: %{"host" => "example.com", "x-token" => "wrong"}})
      )
    end
  end

  describe "query condition parity" do
    test "equals" do
      condition_parity(
        %{"type" => "query", "name" => "a", "operator" => "equals", "value" => "1"},
        base_request(),
        base_request(%{query_string: "a=2"})
      )
    end

    test "exists" do
      condition_parity(
        %{"type" => "query", "pattern" => "b", "operator" => "exists"},
        base_request(),
        base_request(%{query_string: "a=1"})
      )
    end

    test "a name with an empty value checks presence" do
      pipelines = [
        pipeline(%{
          "conditions" => [%{"type" => "query", "name" => "", "pattern" => "b", "value" => ""}]
        })
      ]

      assert_parity(pipelines, [
        {base_request(), :match},
        {base_request(%{query_string: "a=1&b="}), :match},
        {base_request(%{query_string: "a=1"}), :no_match}
      ])
    end

    test "default comparison with nil value checks existence" do
      condition_parity(
        %{"type" => "query", "name" => "b", "operator" => "whatever"},
        base_request(),
        base_request(%{query_string: "a=1"})
      )

      # contracts/matching.md §1: the query name is read from pattern, name and
      # field. Pipelines ignored "field" before 044, so this condition could
      # never find its parameter.
      pipelines = [
        pipeline(%{
          "conditions" => [%{"type" => "query", "field" => "a", "operator" => "exists"}]
        })
      ]

      assert_parity(pipelines, [
        {base_request(), :match},
        {base_request(%{query_string: "b=2"}), :no_match}
      ])
    end
  end

  describe "protocol condition parity" do
    test "equals" do
      condition_parity(
        %{"type" => "protocol", "value" => "https"},
        base_request(),
        base_request(%{scheme: "http", port: 80})
      )
    end

    test "scheme derived from url when scheme is absent" do
      pipelines = [pipeline(%{"conditions" => [%{"type" => "protocol", "value" => "https"}]})]

      request =
        base_request(%{url: "https://example.com/api/users"})
        |> Map.delete(:scheme)
        |> Map.delete(:port)

      assert_parity(pipelines, [{request, :match}])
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
  end

  describe "caller_group condition parity" do
    test "matches a caller in the group only" do
      condition_parity(
        %{"type" => "caller_group", "value" => "partners"},
        base_request(%{auth_info: %{proxy_user_id: "u", groups: ["partners"]}}),
        base_request(%{auth_info: %{proxy_user_id: "u", groups: ["ops"]}})
      )
    end

    test "a request without groups never matches, negated always" do
      plain = [pipeline(%{"conditions" => [%{"type" => "caller_group", "value" => "partners"}]})]

      negated = [
        pipeline(%{
          "conditions" => [%{"type" => "caller_group", "value" => "partners", "negate" => true}]
        })
      ]

      assert_parity(plain, [
        {base_request(), :no_match},
        {base_request(%{auth_info: %{method: :reverse_site}}), :no_match}
      ])

      assert_parity(negated, [
        {base_request(), :match},
        {base_request(%{auth_info: %{groups: ["partners"]}}), :no_match}
      ])
    end
  end

  describe "caller_scope condition parity" do
    test "matches a caller holding the scope only" do
      condition_parity(
        %{"type" => "caller_scope", "value" => "orders:write"},
        base_request(%{auth_info: %{method: :jwt, scopes: ["orders:read", "orders:write"]}}),
        base_request(%{auth_info: %{method: :jwt, scopes: ["orders:read"]}})
      )
    end

    test "a request without scopes never matches, negated always" do
      plain = [pipeline(%{"conditions" => [%{"type" => "caller_scope", "value" => "a"}]})]

      negated = [
        pipeline(%{
          "conditions" => [%{"type" => "caller_scope", "value" => "a", "negate" => true}]
        })
      ]

      assert_parity(plain, [
        {base_request(), :no_match},
        {base_request(%{auth_info: %{method: :api_key, proxy_user_id: "u"}}), :no_match}
      ])

      assert_parity(negated, [
        {base_request(), :match},
        {base_request(%{auth_info: %{scopes: ["a"]}}), :no_match}
      ])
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
      pipelines = [pipeline(%{"conditions" => [%{"type" => "proxy_user", "value" => @user_id}]})]

      assert_parity(pipelines, [
        {base_request(), :no_match},
        {base_request(%{auth_info: nil}), :no_match},
        {base_request(%{auth_info: %{method: :reverse_site}}), :no_match},
        {base_request(%{auth_info: %{proxy_user_id: nil}}), :no_match}
      ])
    end

    test "a blank value matches nothing" do
      pipelines = [pipeline(%{"conditions" => [%{"type" => "proxy_user", "value" => ""}]})]

      assert_parity(pipelines, [
        {base_request(%{auth_info: %{proxy_user_id: @user_id}}), :no_match}
      ])
    end

    test "negated" do
      condition_parity(
        %{"type" => "proxy_user", "value" => @user_id, "negate" => true},
        base_request(%{auth_info: %{proxy_user_id: @other_id}}),
        base_request(%{auth_info: %{proxy_user_id: @user_id}})
      )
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

    test "starts_with" do
      condition_parity(
        %{"type" => "client_ip", "operator" => "starts_with", "value" => "10.0."},
        base_request(),
        base_request(%{client_ip: "192.168.0.1"})
      )
    end

    test "contains" do
      condition_parity(
        %{"type" => "client_ip", "operator" => "contains", "pattern" => "0.0"},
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

    test "in_list" do
      condition_parity(
        %{"type" => "client_ip", "operator" => "in_list", "value" => "10.0.0.1, 10.0.0.2"},
        base_request(%{client_ip: "10.0.0.2"}),
        base_request(%{client_ip: "10.0.0.3"})
      )
    end

    # 044 Matching: the glob, OR equality (the DIVERGENCE in
    # Matching.Conditions' client_ip clause: tests globbed, pipelines compared
    # for equality; the union is kept).
    test "wildcard globs, as on the tests side" do
      pipelines = [
        pipeline(%{
          "conditions" => [
            %{"type" => "client_ip", "operator" => "wildcard", "value" => "10.*"}
          ]
        })
      ]

      assert_parity(pipelines, [
        {base_request(), :match},
        {base_request(%{client_ip: "192.168.0.1"}), :no_match}
      ])
    end
  end

  describe "boolean condition parity" do
    test "ssl" do
      condition_parity(
        %{"type" => "boolean", "field" => "ssl", "value" => true},
        base_request(),
        base_request(%{scheme: "http", port: 80})
      )
    end

    test "has_request_body from the request's bytes" do
      condition_parity(
        %{"type" => "boolean", "field" => "has_request_body", "value" => true},
        base_request(%{body: "data"}),
        base_request(%{body: ""})
      )
    end

    test "has_request_body answers from what the head declares, not the placeholder body" do
      # Pipelines run before the body has arrived: `:body` is empty and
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
        %{"type" => "boolean", "field" => "has_query_params", "value" => "true"},
        base_request(),
        base_request(%{query_string: ""})
      )
    end
  end

  describe "url condition parity" do
    test "equals" do
      condition_parity(
        %{
          "type" => "url",
          "operator" => "equals",
          "pattern" => "https://example.com/api/users?a=1&b=2"
        },
        base_request(),
        base_request(%{query_string: "a=9"})
      )
    end

    test "starts_with" do
      condition_parity(
        %{"type" => "url", "operator" => "starts_with", "pattern" => "https://example.com/api"},
        base_request(),
        base_request(%{path: "/other"})
      )
    end

    test "contains (previously always-true in compiled modules)" do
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

    test "wildcard" do
      condition_parity(
        %{"type" => "url", "operator" => "wildcard", "pattern" => "https://*.com/api/*"},
        base_request(),
        base_request(%{host: "example.org", headers: %{"host" => "example.org"}})
      )
    end

    test "equals_without_query" do
      condition_parity(
        %{
          "type" => "url",
          "operator" => "equals_without_query",
          "pattern" => "https://example.com/api/users?zzz=1"
        },
        base_request(%{query_string: "totally=different"}),
        base_request(%{path: "/api/other"})
      )
    end

    test "path equals_with_query" do
      condition_parity(
        %{"type" => "path", "operator" => "equals_with_query", "pattern" => "/api/users?a=1"},
        base_request(%{query_string: "a=1"}),
        base_request(%{query_string: "a=2"})
      )
    end

    test "url contains + client_ip together (the original over-match probe)" do
      pipelines = [
        pipeline(%{
          "conditions" => [
            %{"type" => "url", "operator" => "contains", "pattern" => "example.com/api"},
            %{"type" => "client_ip", "operator" => "equals", "value" => "10.0.0.1"}
          ]
        })
      ]

      assert_parity(pipelines, [
        {base_request(), :match},
        {base_request(%{client_ip: "9.9.9.9"}), :no_match},
        {base_request(%{path: "/nope", host: "other.org", headers: %{"host" => "other.org"}}),
         :no_match}
      ])
    end
  end

  describe "negated condition parity" do
    # Each of these would be baked into the clause head without `negate`;
    # with it the condition must stay residual and invert in both engines.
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

    test "negated header equals with a value" do
      condition_parity(
        %{"type" => "headers", "pattern" => "X-Token", "value" => "secret", "negate" => true},
        base_request(%{headers: %{"host" => "example.com", "x-token" => "other"}}),
        base_request()
      )
    end

    test "negated header presence" do
      condition_parity(
        %{"type" => "headers", "operator" => "exists", "pattern" => "X-Token", "negate" => true},
        base_request(%{headers: %{"host" => "example.com"}}),
        base_request()
      )
    end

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
  end

  # contracts/matching.md §2 "unknown type": false. Pipelines answered true
  # before 044, so a typo'd or future type silently applied a pipeline to
  # every request on its host.
  describe "unknown type never matches" do
    test "an unknown condition type blocks the pipeline" do
      pipelines = [pipeline(%{"conditions" => [%{"type" => "quantum", "value" => "?"}]})]
      assert_parity(pipelines, [{base_request(), :no_match}])
    end

    # §1: "type" is required; a condition without one is unknown.
    test "a condition without a type blocks the pipeline" do
      pipelines = [pipeline(%{"conditions" => [%{"value" => "?"}]})]
      assert_parity(pipelines, [{base_request(), :no_match}])
    end

    # §2: an unknown condition beside a matching, bakeable one still fails
    # the pipeline — the head proves the path, the residual check refuses.
    test "an unknown condition beside a head-proven one blocks the pipeline" do
      pipelines = [
        pipeline(%{
          "conditions" => [
            %{"type" => "path", "operator" => "equals", "pattern" => "/api/users"},
            %{"type" => "quantum", "value" => "?"}
          ]
        })
      ]

      assert_parity(pipelines, [{base_request(), :no_match}])
    end

    # §2: the next pipeline in the cascade is still reached.
    test "a later pipeline still matches" do
      pipelines = [
        pipeline(%{"id" => "unknown", "priority" => 1, "conditions" => [%{"type" => "quantum"}]}),
        pipeline(%{"id" => "plain", "priority" => 2})
      ]

      assert_parity(pipelines, [{base_request(), ["plain"]}])
    end
  end

  # contracts/matching.md §2 "header / headers": both read.
  describe "headers and header both match" do
    test "both type spellings and every name key agree" do
      for type <- ["header", "headers"], key <- ["pattern", "name", "key", "field"] do
        condition_parity(
          %{"type" => type, key => "X-Token", "operator" => "equals", "value" => "secret"},
          base_request(),
          base_request(%{headers: %{"host" => "example.com", "x-token" => "wrong"}})
        )
      end
    end

    test "both spellings check presence with an empty value" do
      for type <- ["header", "headers"] do
        condition_parity(
          %{"type" => type, "field" => "x-token", "operator" => "equals", "value" => ""},
          base_request(),
          base_request(%{headers: %{"host" => "example.com"}})
        )
      end
    end

    test "a header and a headers condition in one pipeline must both hold" do
      pipelines = [
        pipeline(%{
          "conditions" => [
            %{"type" => "header", "field" => "x-token", "value" => "secret"},
            %{"type" => "headers", "pattern" => "x-extra", "value" => "1"}
          ]
        })
      ]

      assert_parity(pipelines, [
        {base_request(%{
           headers: %{"host" => "example.com", "x-token" => "secret", "x-extra" => "1"}
         }), :match},
        {base_request(), :no_match}
      ])
    end
  end

  # contracts/matching.md §1 lists `host` as a condition type and §2 "host
  # equals" makes it case-insensitive. Pipelines had no `host` clause before
  # 044: the type was unknown and matched every host.
  describe "host case-insensitive" do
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
        base_request(%{host: "EXAMPLE.COM", headers: %{"host" => "EXAMPLE.COM"}}),
        base_request(%{host: "other.org", headers: %{"host" => "other.org"}})
      )
    end

    test "a host condition behind a catch-all host_pattern" do
      pipelines = [
        pipeline(%{
          "host_pattern" => "*",
          "conditions" => [%{"type" => "host", "operator" => "equals", "value" => "Example.Com"}]
        })
      ]

      assert_parity(pipelines, [
        {base_request(), :match},
        {base_request(%{host: "api.example.com", headers: %{"host" => "api.example.com"}}),
         :no_match}
      ])
    end
  end

  describe "body condition parity" do
    @body_contains %{"type" => "request_body", "operator" => "contains", "value" => "needle"}

    test "a body condition reads the body" do
      condition_parity(
        @body_contains,
        base_request(%{method: "POST", body: "a needle"}),
        base_request(%{method: "POST", body: "hay"})
      )
    end

    test "the markers decide a body condition without the body" do
      pipelines = [pipeline(%{"conditions" => [@body_contains]})]

      assert_parity(pipelines, [
        {base_request(%{body: <<>>, body_match: :assumed}), :match},
        {base_request(%{body: "a needle", body_match: :unavailable}), :no_match}
      ])
    end

    test "a negated body condition under the markers" do
      pipelines = [pipeline(%{"conditions" => [Map.put(@body_contains, "negate", true)]})]

      assert_parity(pipelines, [
        {base_request(%{body: <<>>, body_match: :assumed}), :match},
        {base_request(%{body: "hay", body_match: :unavailable}), :no_match}
      ])
    end

    test "the compiled payload says which pipelines read the body" do
      pipelines = [
        pipeline(%{"id" => "with-body", "conditions" => [@body_contains]}),
        pipeline(%{"id" => "without", "priority" => 200, "continue" => true})
      ]

      continuing = [
        pipeline(%{"id" => "with-body", "conditions" => [@body_contains], "continue" => true}),
        List.last(pipelines)
      ]

      {:ok, result} =
        Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), pipelines, version: 1)

      {_request, matched} =
        result.module_name.evaluate_cascade(base_request(%{body: <<>>, body_match: :assumed}))

      assert [%{id: "with-body", body_conditions: true}] = matched

      {:ok, result} =
        Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), continuing, version: 1)

      {_request, matched} =
        result.module_name.evaluate_cascade(base_request(%{body: <<>>, body_match: :assumed}))

      assert [%{body_conditions: true}, %{id: "without", body_conditions: false}] =
               matched
    end
  end

  # ---------------------------------------------------------------------------
  # cascade behavior
  # ---------------------------------------------------------------------------

  describe "cascade parity" do
    test "continue=true collects pipelines and interleaves transformations" do
      prefixer =
        pipeline(%{
          "name" => "prefixer",
          "priority" => 10,
          "continue" => true,
          "conditions" => [%{"type" => "path", "operator" => "starts_with", "pattern" => "/api"}],
          "request_transformations" => [
            %{"type" => "path", "action" => "prefix", "value" => "/v2"}
          ]
        })

      dependent =
        pipeline(%{
          "name" => "dependent",
          "priority" => 20,
          "conditions" => [
            %{"type" => "path", "operator" => "starts_with", "pattern" => "/v2/api"}
          ]
        })

      pipelines = [prefixer, dependent]

      assert_parity(pipelines, [
        {base_request(), [prefixer["id"], dependent["id"]]},
        {base_request(%{path: "/other"}), []}
      ])
    end

    test "continue=false stops the cascade" do
      first = pipeline(%{"name" => "first", "priority" => 10, "continue" => false})
      second = pipeline(%{"name" => "second", "priority" => 20})

      assert_parity([first, second], [{base_request(), [first["id"]]}])
    end

    test "priority order beats list order" do
      low_prio = pipeline(%{"name" => "low", "priority" => 90})
      high_prio = pipeline(%{"name" => "high", "priority" => 5})

      assert_parity([low_prio, high_prio], [{base_request(), [high_prio["id"]]}])
    end

    test "disabled pipelines are ignored" do
      disabled = pipeline(%{"name" => "disabled", "priority" => 1, "enabled" => false})
      active = pipeline(%{"name" => "active", "priority" => 2})

      assert_parity([disabled, active], [{base_request(), [active["id"]]}])
    end

    # The compiled cascade keeps a match slot from the previous pass when the
    # inputs it is derived from are unchanged. These rewrite exactly those
    # inputs and match the next pipeline on the slot.

    defp continue_pipeline(name, transformations) do
      pipeline(%{
        "name" => name,
        "priority" => 10,
        "continue" => true,
        "conditions" => [%{"type" => "path", "operator" => "starts_with", "pattern" => "/api"}],
        "request_transformations" => transformations
      })
    end

    test "a host rewrite moves the request onto an exact-host pipeline" do
      rewriter =
        continue_pipeline("host rewriter", [
          %{"type" => "rewrite_host", "target_host" => "backend.example.org"}
        ])

      on_new_host =
        pipeline(%{
          "name" => "new host",
          "priority" => 20,
          "host_pattern" => "backend.example.org"
        })

      on_old_host =
        pipeline(%{"name" => "old host", "priority" => 30, "host_pattern" => "example.com"})

      assert_parity([rewriter, on_new_host, on_old_host], [
        {base_request(), [rewriter["id"], on_new_host["id"]]},
        {base_request(%{path: "/other"}), [on_old_host["id"]]}
      ])
    end

    test "a URL rewrite moves host, port, path and query for the next pipeline" do
      rewriter =
        continue_pipeline("url rewriter", [
          %{"type" => "rewrite_url", "target_url" => "http://other.example.net:8080/v9/x?z=1"}
        ])

      on_new_url =
        pipeline(%{
          "name" => "new url",
          "priority" => 20,
          "host_pattern" => "other.example.net",
          "conditions" => [
            port_condition(8080),
            %{"type" => "path", "operator" => "equals", "pattern" => "/v9/x"},
            %{"type" => "query", "operator" => "equals", "name" => "z", "value" => "1"}
          ]
        })

      on_old_host =
        pipeline(%{"name" => "old host", "priority" => 30, "host_pattern" => "example.com"})

      assert_parity([rewriter, on_new_url, on_old_host], [
        {base_request(), [rewriter["id"], on_new_url["id"]]}
      ])
    end

    test "without a :host field, a changed Host header moves the request" do
      header_rewriter =
        continue_pipeline("host header", [
          %{"type" => "headers", "set" => %{"Host" => "b.example.org"}}
        ])

      on_new_host =
        pipeline(%{"name" => "new host", "priority" => 20, "host_pattern" => "b.example.org"})

      on_old_host =
        pipeline(%{"name" => "old host", "priority" => 30, "host_pattern" => "a.example.org"})

      request = base_request(%{host: nil, port: nil, headers: %{"host" => "a.example.org"}})

      assert_parity([header_rewriter, on_new_host, on_old_host], [
        {request, [header_rewriter["id"], on_new_host["id"]]}
      ])

      assert_parity([header_rewriter, on_old_host], [{request, [header_rewriter["id"]]}])
    end

    test "a header added by one pipeline is matched by the next, on an unchanged host" do
      tagger =
        continue_pipeline("tagger", [%{"type" => "headers", "add" => %{"X-Stage" => "one"}}])

      on_tag =
        pipeline(%{
          "name" => "tagged",
          "priority" => 20,
          "host_pattern" => "example.com",
          "conditions" => [
            %{"type" => "path", "operator" => "equals", "pattern" => "/api/users"},
            %{"type" => "header", "operator" => "equals", "name" => "x-stage", "value" => "one"}
          ]
        })

      assert_parity([tagger, on_tag], [
        {base_request(), [tagger["id"], on_tag["id"]]},
        {base_request(%{host: "EXAMPLE.com"}), [tagger["id"], on_tag["id"]]}
      ])
    end
  end

  # ---------------------------------------------------------------------------
  # has_pipelines_for_host?
  # ---------------------------------------------------------------------------

  describe "has_pipelines_for_host? soundness" do
    test "exact patterns are case-insensitive like interpreted host matching" do
      {:ok, result} =
        Pipelines.Compiler.compile_pipelines(
          Ecto.UUID.generate(),
          [pipeline(%{"host_pattern" => "API.Example.com"})],
          version: 1
        )

      assert result.module_name.has_pipelines_for_host?("api.example.com")
      assert result.module_name.has_pipelines_for_host?("API.EXAMPLE.COM")
      refute result.module_name.has_pipelines_for_host?("other.org")
    end

    test "wildcard patterns match via regex" do
      {:ok, result} =
        Pipelines.Compiler.compile_pipelines(
          Ecto.UUID.generate(),
          [pipeline(%{"host_pattern" => "*.example.com"})],
          version: 1
        )

      assert result.module_name.has_pipelines_for_host?("api.example.com")
      refute result.module_name.has_pipelines_for_host?("other.org")
    end

    test "catch-all pattern returns true for everything" do
      {:ok, result} =
        Pipelines.Compiler.compile_pipelines(Ecto.UUID.generate(), [pipeline(%{})], version: 1)

      assert result.module_name.has_pipelines_for_host?("anything.at.all")
    end

    # The host check reads patterns with `HostPattern.parse/1`, as the
    # interpreted matcher and its index do: suffix any depth, never the
    # apex, a malformed pattern left out.
    test "agrees with the interpreted index tier by tier" do
      patterns = ["api.example.com", "*.svc.example.com", "*.local", "api.ms.com"]

      {:ok, result} =
        Pipelines.Compiler.compile_pipelines(
          Ecto.UUID.generate(),
          Enum.map(patterns, &pipeline(%{"host_pattern" => &1})),
          version: 1
        )

      index = Index.build(Enum.map(patterns, &{&1, &1}))

      for host <- [
            "api.example.com",
            "API.example.com.",
            "a.b.svc.example.com",
            "svc.example.com",
            "erp.local",
            "local",
            "api-1.ms.com",
            "api.ms.com",
            "other.org"
          ] do
        assert result.module_name.has_pipelines_for_host?(host) ==
                 Index.any_for?(index, host),
               host
      end
    end

    # A glob, a regex or a `:port` matches nothing (`Matcher.parse_host_pattern/1`),
    # so it names no host either.
    test "an unsupported pattern names no host" do
      patterns = ["api.example.com:8443", "*.local:443", "api-*.ms.com"]

      {:ok, result} =
        Pipelines.Compiler.compile_pipelines(
          Ecto.UUID.generate(),
          Enum.map(patterns, &pipeline(%{"host_pattern" => &1})),
          version: 1
        )

      for host <- ["api.example.com", "erp.local", "api-1.ms.com"] do
        refute result.module_name.has_pipelines_for_host?(host), host
      end
    end

    test "every any-host spelling is a catch-all" do
      for pattern <- ["*", ".*", "^.*$"] do
        {:ok, result} =
          Pipelines.Compiler.compile_pipelines(
            Ecto.UUID.generate(),
            [pipeline(%{"host_pattern" => pattern})],
            version: 1
          )

        assert result.module_name.has_pipelines_for_host?("anything.at.all"), pattern
      end
    end
  end

  # ---------------------------------------------------------------------------
  # configuration overrides
  # ---------------------------------------------------------------------------

  describe "configuration steps" do
    # Both evaluators must hand the forwarders the same directives for the
    # same cascade: each matched pipeline's steps run, and the directives
    # merge per key, the last (innermost) pipeline to set a key winning.
    defp override_pipelines do
      [
        pipeline(%{
          "name" => "first",
          "priority" => 10,
          "continue" => true,
          "conditions" => [%{"type" => "path", "operator" => "starts_with", "value" => "/api"}],
          "metadata" => %{"timeout_ms" => "2000", "retry_policy" => "safe_methods"}
        }),
        pipeline(%{
          "name" => "second",
          "priority" => 20,
          "continue" => false,
          "conditions" => [%{"type" => "path", "operator" => "starts_with", "value" => "/api"}],
          "metadata" => %{"timeout_ms" => 9_000, "protocol_preference" => "http2_preferred"}
        })
      ]
    end

    test "the compiled cascade records each pipeline's directives" do
      tenant = Ecto.UUID.generate()

      {:ok, result} =
        Pipelines.Compiler.compile_pipelines(tenant, override_pipelines(), version: 1)

      {_transformed, matched} = result.module_name.evaluate_cascade(base_request())

      assert [
               %{name: "first", directives: %{timeout_ms: 2_000, retry_policy: :safe}},
               %{
                 name: "second",
                 directives: %{timeout_ms: 9_000, protocol_preference: :http2}
               }
             ] = matched
    end

    test "compiled and interpreted evaluation agree on the merged directives" do
      pipelines = override_pipelines()
      tenant = Ecto.UUID.generate()
      {:ok, result} = Pipelines.Compiler.compile_pipelines(tenant, pipelines, version: 1)

      {_transformed, matched} = result.module_name.evaluate_cascade(base_request())
      compiled = matched |> Enum.map(& &1.directives) |> Pipelines.Runner.merge_directives()

      {:ok, tracked, _applied} =
        Pipelines.Evaluator.evaluate(
          base_request(),
          @tenant,
          Enum.map(pipelines, &pipeline_struct/1),
          compiled_version_override: 0
        )

      assert tracked.directives == compiled

      assert compiled == %{
               timeout_ms: 9_000,
               retry_policy: :safe,
               protocol_preference: :http2
             }
    end

    test "a request that matches no pipeline carries no directives" do
      structs = Enum.map(override_pipelines(), &pipeline_struct/1)

      {:ok, tracked, []} =
        Pipelines.Evaluator.evaluate(base_request(%{path: "/other"}), @tenant, structs,
          compiled_version_override: 0
        )

      assert tracked.directives == %{}
    end
  end

  # ---------------------------------------------------------------------------
  # source, target and variables (042)
  # ---------------------------------------------------------------------------

  describe "source, target and variables parity" do
    defp step(plugin, settings), do: %{"plugin" => plugin, "settings" => settings}

    defp exchange_pipelines do
      [
        pipeline(%{
          "priority" => 10,
          "continue" => true,
          "steps" => [
            step("transform", %{
              "direction" => "request",
              "source" => %{"in" => "request_headers", "name" => "x-token"},
              "target" => %{"in" => "vars", "name" => "token"},
              "actions" => [%{"action" => "prepend", "value" => "t-"}]
            }),
            step("script", %{
              "direction" => "request",
              "language" => "lua",
              "source" => "return req.query.a .. '/' .. vars.token",
              "target" => %{"in" => "query", "name" => "joined"}
            })
          ]
        }),
        # Its variables are its own (spec 063 S3): it writes the token it
        # reads.
        pipeline(%{
          "priority" => 20,
          "steps" => [
            step("transform", %{
              "direction" => "request",
              "source" => %{"in" => "request_headers", "name" => "x-token"},
              "target" => %{"in" => "vars", "name" => "token"},
              "actions" => [%{"action" => "prepend", "value" => "t-"}]
            }),
            step("rewrite", %{
              "direction" => "request",
              "rewrites" => [%{"type" => "headers", "set" => %{"X-Joined" => "${var.token}"}}]
            })
          ]
        })
      ]
    end

    test "variables, a query written from a script and ${var.…} agree" do
      pipelines = exchange_pipelines()
      request = base_request()

      assert_parity(pipelines, [{request, :match}])

      {interpreted_request, _ids} = interpreted(pipelines, request)
      {compiled_request, _ids} = compiled(pipelines, request)

      assert interpreted_request.pipeline_vars == %{"token" => "t-secret"}
      assert compiled_request.pipeline_vars == interpreted_request.pipeline_vars
      assert compiled_request.query_string == "a=1&b=2&joined=1%2Ft-secret"
      assert compiled_request.headers["X-Joined"] == "t-secret"
    end

    test "the compiled steps carry what the later phases need" do
      tenant = Ecto.UUID.generate()

      {:ok, result} =
        Pipelines.Compiler.compile_pipelines(tenant, exchange_pipelines(), version: 1)

      {_request, [first | _]} = result.module_name.evaluate_cascade(base_request())
      %{flow: %{request: [transform, script]}} = first

      assert transform.exchange? and script.exchange?
      assert script.needs == [:request]
      assert script.opts.reads == %{fields: ["req.query", "vars"], unknown: false}
    end
  end
end
