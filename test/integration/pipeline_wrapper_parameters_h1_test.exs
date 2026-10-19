defmodule ReactiveProxy.Integration.PipelineWrapperParametersH1Test do
  @moduledoc """
  A wrapper's wrapper parameters at the HTTP/1.1 reverse door (spec 059
  FR-021, FR-025, scenarios 10, 15 and 16, Q4, Q9, Q10): the health onion.

  `health` (priority 50, GET and a path ending in /health, Continue)
  declares the wrapper parameter `health` (required, JSON) and reads
  `input.health` in its After into the header `x-health` (`missing` when
  it reads nothing). The endpoints at priority 100 fill it with a To row
  to `{"in": "wrapper"}`, unless the request says `?skip`.

    * An endpoint that filled it: the wrapper's After reads it (10), also
      through an `input` condition.
    * One that skipped it: the wrapper's Continue fails with
      `input_error` before its After runs, and a Try around the Continue
      catches it (15).
    * No endpoint pipeline (the site's upstream answers), or a catch-all
      that fills nothing: not checked, the value reads as missing (16,
      Q9).
    * An optional wrapper parameter with a default reads as its default
      when the endpoint did not write it.
    * A Call to the wrapper skips its Continue, so nothing inside fills
      it: the called wrapper reads it as missing (it has no default).
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo.
  use ReactiveProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import ReactiveProxy.PipelineFactory, only: [insert_pipeline: 1]
  import ReactiveProxy.ReverseProxyTestHelpers

  alias ReactiveProxy.Pipelines

  @continue %{"id" => "next", "plugin" => "continue"}

  defp path(operator, pattern),
    do: %{"type" => "path", "operator" => operator, "pattern" => pattern}

  defp method(value), do: %{"type" => "method", "operator" => "equals", "value" => value}

  defp respond(id, status, body),
    do: %{"id" => id, "plugin" => "respond", "settings" => %{"status" => status, "body" => body}}

  # Fills the wrapper parameter `health` with what `source` returns, unless
  # `?skip`.
  defp provide_unless_skip(source),
    do: %{
      "id" => "maybe",
      "type" => "choice",
      "branches" => [
        %{
          "when" => [%{"type" => "query", "operator" => "exists", "pattern" => "skip"}],
          "steps" => []
        }
      ],
      "otherwise" => [
        %{
          "id" => "provide",
          "plugin" => "script",
          "settings" => %{
            "language" => "lua",
            "source" => source,
            "targets" => [
              %{"output" => "body", "to" => %{"in" => "wrapper", "name" => "health"}}
            ]
          }
        }
      ]
    }

  @health [%{"name" => "health", "required" => true, "type" => "json", "kind" => "wrapper"}]

  @read_health %{
    "id" => "health-status",
    "plugin" => "script",
    "settings" => %{
      "language" => "lua",
      "source" =>
        "if input.health == nil then return \"missing\" end return json.encode(input.health)",
      "targets" => [
        %{"output" => "body", "to" => %{"in" => "response_headers", "name" => "x-health"}}
      ]
    }
  }

  defp add(ctx, attrs) do
    pipeline =
      insert_pipeline(
        Map.merge(
          %{
            tenant_id: ctx.tenant.id,
            host_pattern: ctx.host,
            enabled: true,
            before: [],
            implementation: [],
            after: []
          },
          attrs
        )
      )

    Pipelines.Engine.clear_cache(ctx.tenant.id)
    pipeline
  end

  defp wrapper(ctx, implementation \\ [@continue], parameters \\ @health) do
    add(ctx, %{
      name: "health",
      priority: 50,
      conditions: [path("regex", "/health$"), method("GET")],
      parameters: parameters,
      implementation: implementation,
      after: [@read_health]
    })
  end

  defp own_endpoint(ctx, source \\ ~s|return {db = "up"}|) do
    add(ctx, %{
      name: "svc · GET /health",
      priority: 100,
      conditions: [method("GET"), path("equals", "/svc/v1/health")],
      before: [provide_unless_skip(source)],
      implementation: [respond("answer", 200, "svc ok")]
    })
  end

  defp get(ctx, path), do: h1_request(ctx.http_port, "GET", path, [{"Host", ctx.host}])

  setup do
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    host = unique_hostname("wrapper-params")
    upstream = start_upstream!(body: "upstream-ok")
    create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)

    %{http_port: listeners.http_port, tenant: tenant, host: host, upstream: upstream}
  end

  test "scenario 10: the endpoint fills it, the wrapper's After reads it", ctx do
    wrapper(ctx)
    own_endpoint(ctx)

    assert {:ok, response} = get(ctx, "/svc/v1/health")
    assert response.status == 200
    assert response.body == "svc ok"
    assert header_value(response.headers, "x-health") == ~s({"db":"up"})
  end

  test "an input condition in the wrapper's After reads it", ctx do
    choice = %{
      "id" => "healthy",
      "type" => "choice",
      "branches" => [
        %{
          "when" => [
            %{
              "type" => "input",
              "name" => "health",
              "path" => "db",
              "operator" => "equals",
              "value" => "up"
            }
          ],
          "steps" => [
            %{
              "id" => "mark-up",
              "plugin" => "rewrite",
              "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-db" => "up"}}]}
            }
          ]
        }
      ],
      "otherwise" => []
    }

    add(ctx, %{
      name: "health",
      priority: 50,
      conditions: [path("regex", "/health$"), method("GET")],
      parameters: @health,
      implementation: [@continue],
      after: [choice]
    })

    own_endpoint(ctx)

    assert {:ok, response} = get(ctx, "/svc/v1/health")
    assert header_value(response.headers, "x-db") == "up"
  end

  test "a JSON text is converted to its value", ctx do
    wrapper(ctx)
    own_endpoint(ctx, ~s|return '[{"name":"db","ok":true}]'|)

    assert {:ok, response} = get(ctx, "/svc/v1/health")
    assert header_value(response.headers, "x-health") == ~s([{"name":"db","ok":true}])
  end

  test "an endpoint behind an Upstream step is checked too", ctx do
    wrapper(ctx)

    add(ctx, %{
      name: "up · GET /health",
      priority: 100,
      conditions: [method("GET"), path("equals", "/up/v1/health")],
      before: [provide_unless_skip(~s|return {db = "up"}|)],
      implementation: [%{"id" => "up", "plugin" => "upstream"}]
    })

    assert {:ok, response} = get(ctx, "/up/v1/health")
    assert response.body == "upstream-ok"
    assert header_value(response.headers, "x-health") == ~s({"db":"up"})

    assert {:ok, response} = get(ctx, "/up/v1/health?skip=1")
    assert response.status >= 500
    assert header_value(response.headers, "x-health") == nil
  end

  describe "scenario 15: the endpoint skipped it" do
    test "the wrapper's Continue fails before its After runs", ctx do
      wrapper(ctx)
      own_endpoint(ctx)

      assert {:ok, response} = get(ctx, "/svc/v1/health?skip=1")
      assert response.status >= 500
      refute response.body == "svc ok"
      assert header_value(response.headers, "x-health") == nil
    end

    test "a Try around the Continue catches input_error", ctx do
      wrapper(ctx, [
        %{
          "id" => "guard",
          "type" => "try",
          "steps" => [@continue],
          "catches" => [
            %{
              "errors" => ["input_error"],
              "steps" => [respond("unhealthy", 503, "${error.message}")],
              "then" => "propagate"
            }
          ]
        }
      ])

      own_endpoint(ctx)

      assert {:ok, response} = get(ctx, "/svc/v1/health?skip=1")
      assert response.status == 503
      assert response.body =~ "health"
      assert response.body =~ "svc · GET /health"
    end
  end

  describe "scenario 16 and Q9: no endpoint that fills it" do
    test "the site's upstream answers: not checked, the value reads as missing", ctx do
      wrapper(ctx)
      own_endpoint(ctx)

      assert {:ok, response} = get(ctx, "/unknown-api/v1/health")
      assert response.status == 200
      assert response.body == "upstream-ok"
      assert header_value(response.headers, "x-health") == "missing"
    end

    test "a catch-all that fills nothing answers its 404 through the wrapper", ctx do
      wrapper(ctx)
      own_endpoint(ctx)

      add(ctx, %{
        name: "not found",
        priority: 900,
        conditions: [],
        implementation: [respond("nf", 404, "not found")]
      })

      assert {:ok, response} = get(ctx, "/unknown-api/v1/health")
      assert response.status == 404
      assert response.body == "not found"
      assert header_value(response.headers, "x-health") == "missing"
    end
  end

  describe "a default" do
    test "is read when the endpoint did not write it", ctx do
      wrapper(ctx, [@continue], [
        %{
          "name" => "health",
          "type" => "json",
          "kind" => "wrapper",
          "default" => ~s({"db":"assumed"})
        }
      ])

      own_endpoint(ctx)

      assert {:ok, response} = get(ctx, "/svc/v1/health?skip=1")
      assert response.status == 200
      assert response.body == "svc ok"
      assert header_value(response.headers, "x-health") == ~s({"db":"assumed"})

      assert {:ok, response} = get(ctx, "/svc/v1/health")
      assert header_value(response.headers, "x-health") == ~s({"db":"up"})
    end
  end

  describe "a Call to the wrapper" do
    test "skips its Continue: the called wrapper reads its wrapper parameter as missing", ctx do
      health = wrapper(ctx)

      add(ctx, %{
        name: "caller",
        priority: 100,
        conditions: [method("GET"), path("equals", "/caller")],
        implementation: [respond("answer", 200, "caller ok")],
        after: [
          %{
            "id" => "check",
            "plugin" => "call",
            "settings" => %{"pipeline_id" => health.id, "inputs" => [], "targets" => []}
          }
        ]
      })

      assert {:ok, response} = get(ctx, "/caller")
      assert response.status == 200
      assert response.body == "caller ok"
      assert header_value(response.headers, "x-health") == "missing"
    end
  end
end
