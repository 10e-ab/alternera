defmodule AlterneraProxy.Pipelines.AllowedMethodsTest do
  @moduledoc """
  `Pipelines.AllowedMethods`: the methods of the pipelines that match a
  request but for their method condition, which pipelines count, and the
  same list from a compiled module's `match_definitions/0` as from the
  interpreted pipelines; `${allowed_methods}` computed only for a template
  that names it.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.HttpUtils
  alias AlterneraProxy.Pipelines.AllowedMethods
  alias AlterneraProxy.Pipelines.Compiler
  alias AlterneraProxy.Pipelines.Runner

  @host "api.example.test"

  defp path(value), do: %{"type" => "path", "operator" => "equals", "pattern" => value}
  defp method(value), do: %{"type" => "method", "value" => value}
  defp pivot(plugin), do: %{"id" => plugin, "plugin" => plugin, "settings" => %{}}

  # A pipeline as the compiler takes it.
  defp pipeline(name, priority, conditions, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => Ecto.UUID.generate(),
        "name" => name,
        "enabled" => true,
        "priority" => priority,
        "host_pattern" => @host,
        "conditions" => conditions,
        "before" => [],
        "implementation" => [],
        "after" => []
      },
      attrs
    )
  end

  # The fields the interpreted cache's entries carry.
  defp cached(pipelines) do
    for p <- pipelines, p["enabled"] != false do
      %{
        id: p["id"],
        priority: p["priority"],
        host_pattern: p["host_pattern"],
        conditions: p["conditions"],
        implementation: p["implementation"],
        private: p["private"] == true
      }
    end
  end

  defp request(method, path, overrides \\ %{}) do
    Map.merge(
      %{
        method: method,
        path: path,
        host: @host,
        scheme: "https",
        port: 443,
        url: "https://#{@host}#{path}",
        query_string: "",
        headers: %{}
      },
      overrides
    )
  end

  defp compiled(pipelines) do
    {:ok, result} = Compiler.compile_pipelines(Ecto.UUID.generate(), pipelines, version: 1)
    result.module_name
  end

  # The list from both sources, asserted equal.
  defp both(pipelines, request) do
    module = compiled(pipelines)
    interpreted = AllowedMethods.candidates(cached(pipelines), request)
    from_module = AllowedMethods.for_request(Map.put(request, :pipeline_set, module))

    assert from_module == interpreted,
           "compiled #{inspect(from_module)} != interpreted #{inspect(interpreted)} " <>
             "for #{request.method} #{request.path}"

    interpreted
  end

  # An API of endpoint pipelines and a last-resort one.
  defp api do
    [
      pipeline("ping GET", 10, [path("/v1/ping"), method("GET")]),
      pipeline("orders read/write", 20, [path("/v1/orders"), method(["get", "POST"])]),
      pipeline("orders delete", 30, [method("DELETE"), path("/v1/orders")]),
      pipeline("ping head", 40, [path("/v1/ping"), method("HEAD")], %{"enabled" => false}),
      pipeline("not found", 900, [])
    ]
  end

  describe "which pipelines count" do
    test "a path served under another method lists that method; an unknown path none" do
      assert both(api(), request("DELETE", "/v1/ping")) == ["GET"]
      assert both(api(), request("GET", "/v1/nope")) == []
    end

    test "a list value is any of its methods, upcased, in priority order, once" do
      assert both(api(), request("PUT", "/v1/orders")) == ["GET", "POST", "DELETE"]
    end

    test "the request's own method is listed when a pipeline allows it" do
      assert both(api(), request("GET", "/v1/ping")) == ["GET"]
    end

    test "a disabled pipeline does not count" do
      refute "HEAD" in both(api(), request("DELETE", "/v1/ping"))
    end

    test "a private pipeline does not count" do
      helper = pipeline("helper", 5, [path("/v1/ping"), method("PATCH")], %{"private" => true})

      assert both([helper | api()], request("DELETE", "/v1/ping")) == ["GET"]
    end

    test "another host does not count" do
      assert both(api(), request("DELETE", "/v1/ping", %{host: "other.example.test"})) == []
    end

    test "a Port condition counts only on that port" do
      port = %{"type" => "port", "operator" => "equals", "value" => 8443}
      pipelines = [pipeline("ported", 10, [path("/a"), method("GET"), port])]

      assert both(pipelines, request("POST", "/a", %{port: 8443})) == ["GET"]
      assert both(pipelines, request("POST", "/a")) == []
    end

    test "a pipeline without a method condition never contributes" do
      pipelines = [pipeline("any method", 10, [path("/a")])]
      assert both(pipelines, request("POST", "/a")) == []
    end

    test "a negated method condition does not contribute" do
      pipelines = [
        pipeline("not delete", 10, [path("/a"), Map.put(method("DELETE"), "negate", true)])
      ]

      assert both(pipelines, request("DELETE", "/a")) == []
    end

    test "a disabled method condition is no method condition" do
      pipelines = [pipeline("off", 10, [path("/a"), Map.put(method("GET"), "enabled", false)])]
      assert both(pipelines, request("POST", "/a")) == []
    end

    test "two method conditions allow only the methods both name" do
      pipelines = [
        pipeline("both", 10, [
          path("/a"),
          method(["GET", "PUT", "PATCH"]),
          method(["PATCH", "GET"])
        ])
      ]

      assert both(pipelines, request("POST", "/a")) == ["GET", "PATCH"]
    end

    test "a pipeline with a body condition does not contribute" do
      body = %{"type" => "request_body", "operator" => "contains", "value" => "x"}
      pipelines = [pipeline("body", 10, [path("/a"), method("POST"), body])]
      assert both(pipelines, request("GET", "/a")) == []
    end

    test "a Continue pipeline never contributes: a method-limited wrapper lists no method" do
      health = %{"type" => "path", "operator" => "regex", "pattern" => "/health$"}

      pipelines = [
        pipeline("health wrapper", 10, [health, method("GET")], %{
          "implementation" => [pivot("continue")]
        }),
        pipeline("sapi health", 20, [path("/sapi/v1/health"), method("GET")]),
        pipeline("not found", 900, [])
      ]

      assert both(pipelines, request("DELETE", "/other-api/v1/health")) == []
      assert both(pipelines, request("DELETE", "/sapi/v1/health")) == ["GET"]
    end

    test "a Continue inside a Try is still a Continue; an Upstream ends the set and counts" do
      try_continue = %{"type" => "try", "steps" => [pivot("continue")], "catches" => []}

      pipelines = [
        pipeline("wrapped", 10, [path("/a"), method("PUT")], %{
          "implementation" => [try_continue]
        }),
        pipeline("disabled continue", 15, [path("/a"), method("PATCH")], %{
          "implementation" => [Map.put(pivot("continue"), "enabled", false)]
        }),
        pipeline("upstream", 20, [path("/a"), method("GET")], %{
          "implementation" => [pivot("upstream")]
        })
      ]

      assert both(pipelines, request("POST", "/a")) == ["PATCH", "GET"]
    end

    test "a condition other than the method that fails keeps the pipeline out" do
      header = %{
        "type" => "header",
        "name" => "X-Version",
        "operator" => "equals",
        "value" => "2"
      }

      pipelines = [pipeline("v2", 10, [path("/a"), method("GET"), header])]

      assert both(pipelines, request("POST", "/a")) == []
      assert both(pipelines, request("POST", "/a", %{headers: %{"X-Version" => "2"}})) == ["GET"]
    end
  end

  test "a {{NAME}} method value resolves as the matcher resolves it" do
    tenant = create_tenant()
    create_variable(tenant.id, "WRITE_METHOD", "put")
    pipelines = [pipeline("templated", 10, [path("/a"), method("{{WRITE_METHOD}}")])]

    assert AllowedMethods.candidates(
             cached(pipelines),
             request("GET", "/a", %{tenant_id: tenant.id})
           ) == ["PUT"]
  end

  test "without a pipeline set or a tenant: none" do
    assert AllowedMethods.for_request(request("DELETE", "/v1/ping")) == []
    assert AllowedMethods.for_request(nil) == []
  end

  test "a compiled module names its enabled pipelines' match facts in priority order" do
    definitions = compiled(api()).match_definitions()

    assert Enum.map(definitions, & &1.priority) == [10, 20, 30, 900]
    assert %{host_pattern: @host, conditions: [_, _], continue?: false} = hd(definitions)

    wrapper = pipeline("wrapper", 5, [method("GET")], %{"implementation" => [pivot("continue")]})
    assert %{continue?: true} = hd(compiled([wrapper | api()]).match_definitions())
  end

  describe "${allowed_methods}" do
    test "resolves to the list as an Allow header writes it" do
      data = Map.put(request("PUT", "/v1/orders"), :pipeline_set, compiled(api()))

      assert HttpUtils.resolve_variables("Allow: ${allowed_methods}", data) ==
               "Allow: GET, POST, DELETE"

      assert HttpUtils.resolve_variables(
               "[${allowed_methods}]",
               Map.put(request("GET", "/v1/nope"), :pipeline_set, compiled(api()))
             ) == "[]"
    end

    test "a template that does not name it never computes it" do
      data = Map.put(request("GET", "/x"), :pipeline_set, __MODULE__.Spy)
      Process.put(:allowed_methods_spy, self())

      HttpUtils.resolve_variables("${method} ${path}", data)
      refute_received :match_definitions

      HttpUtils.resolve_variables("${allowed_methods} ${allowed_methods}", data)
      assert_received :match_definitions
      refute_received :match_definitions
    end
  end

  describe "req.allowed_methods" do
    defp run_script(source) do
      sections = %{
        on_receive: [
          %{
            "plugin" => "script",
            "settings" => %{
              "language" => "lua",
              "source" => source,
              "target" => %{"in" => "vars", "name" => "out"}
            }
          }
        ]
      }

      pipeline =
        %{id: "p", name: "p", tenant_id: "t", priority: 100, continue: false}
        |> Map.merge(
          Runner.prepare(sections, %{tenant_id: "t", pipeline_id: "p", pipeline_name: "p"})
        )

      Process.put(:allowed_methods_spy, self())
      request = Map.put(request("GET", "/x"), :pipeline_set, __MODULE__.Spy)
      Runner.run_request(pipeline, request).message.pipeline_vars["out"]
    end

    test "a script that names it reads the list; one that does not never computes it" do
      assert run_script("return req.method") == "GET"
      refute_received :match_definitions

      assert run_script("return #req.allowed_methods") == 0
      assert_received :match_definitions
    end
  end

  defmodule Spy do
    @moduledoc false
    def match_definitions do
      send(Process.get(:allowed_methods_spy), :match_definitions)
      []
    end
  end
end
