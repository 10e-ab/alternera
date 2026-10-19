defmodule ReactiveProxy.Pipelines.ValidationWrapperParametersTest do
  @moduledoc """
  The save checks for a wrapper's wrapper parameters (spec 059 FR-020 to
  FR-024, scenarios 11 to 14 and 17, Q10), through `Pipelines.Validation`
  as the editor, the JSON:API and the MCP tools reach them:

    * the declaration (`parameters` entries of kind `wrapper`): only on a
      pipeline whose Implementation is a Continue; a default is allowed;
    * the wrapper reads a wrapper parameter as `input.<name>` only after
      its Continue, and only the names it declares (scenario 11); a call
      parameter is still read anywhere;
    * an inner pipeline may write (`{"in": "wrapper"}`) only a name some
      wrapper that matches or may match it declares (scenario 14), and
      not from a step that runs after the response head reached the
      wrapper (scenario 17);
    * a Call passing a wrapper parameter of its callee is refused: the
      pipelines inside the callee fill it, not a caller;
    * warnings: a wrapper names each endpoint that matches and does not
      fill a required wrapper parameter (scenario 13), an endpoint each
      wrapper that matches it and has a required one it does not fill
      (scenario 12); "may match" is not warned about (Q5, Q9);
    * a wrapper with no wrapper parameters behaves as before (FR-026).
  """
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias ReactiveProxy.Pipelines.Validation

  @host "health.example.com"
  @continue %{"id" => "next", "plugin" => "continue"}
  @health [%{"name" => "health", "required" => true, "type" => "json", "kind" => "wrapper"}]

  setup do
    tenant = ReactiveProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp path(operator, pattern),
    do: %{"type" => "path", "operator" => operator, "pattern" => pattern}

  defp method(value), do: %{"type" => "method", "operator" => "equals", "value" => value}

  defp respond(id),
    do: %{"id" => id, "plugin" => "respond", "settings" => %{"status" => 200, "body" => "ok"}}

  # A Script whose result goes to the wrapper parameter `<name>`.
  defp fill(name, id \\ nil),
    do: %{
      "id" => id || "fill-#{name}",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return {ok = true}",
        "targets" => [%{"output" => "body", "to" => %{"in" => "wrapper", "name" => name}}]
      }
    }

  # A script that reads `input.<name>` into a response header (a request
  # header in a request step).
  defp read_input(name, id \\ "health-status", where \\ "response_headers"),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return json.encode(input.#{name})",
        "targets" => [
          %{"output" => "body", "to" => %{"in" => where, "name" => "X-Health"}}
        ]
      }
    }

  defp call(id, callee, names),
    do: %{
      "id" => id,
      "plugin" => "call",
      "settings" => %{
        "pipeline_id" => callee,
        "inputs" => Enum.map(names, &%{"name" => &1, "value" => "x"}),
        "targets" => []
      }
    }

  defp wrapper(t, extra \\ %{}) do
    insert_pipeline(
      Map.merge(
        %{
          tenant_id: t,
          name: "platform · health",
          host_pattern: @host,
          priority: 50,
          conditions: [path("regex", "/health$"), method("GET")],
          parameters: @health,
          before: [],
          implementation: [@continue],
          after: [read_input("health")]
        },
        extra
      )
    )
  end

  defp endpoint_attrs(name, path, before) do
    %{
      name: name,
      host_pattern: @host,
      priority: 100,
      conditions: [method("GET"), path("equals", path)],
      before: before,
      implementation: [respond("answer")]
    }
  end

  defp endpoint(t, name, path, before),
    do: insert_pipeline(Map.merge(endpoint_attrs(name, path, before), %{tenant_id: t, after: []}))

  describe "the declaration" do
    test "is stored normalized on a wrapper, with its kind", %{tenant_id: t} do
      assert [
               %{
                 "name" => "health",
                 "required" => true,
                 "type" => "json",
                 "kind" => "wrapper"
               }
             ] = wrapper(t).parameters
    end

    test "is refused on a pipeline whose Implementation is not a Continue", %{tenant_id: t} do
      result =
        Validation.validate(
          Map.put(endpoint_attrs("e", "/a/health", []), :parameters, @health),
          tenant_id: t
        )

      refute result.valid

      assert Enum.any?(
               result.errors,
               &(&1.field == "parameters" and
                   &1.message =~ "wrapper parameter(s) health: only a pipeline whose " and
                   &1.message =~ "Continue")
             )
    end

    test "a wrapper parameter may take a default", %{tenant_id: t} do
      result =
        Validation.validate(
          %{
            parameters: [
              %{"name" => "health", "type" => "json", "kind" => "wrapper", "default" => "[]"}
            ]
          },
          tenant_id: t,
          pipeline: wrapper(t)
        )

      assert result.valid
    end
  end

  describe "the wrapper's reads" do
    test "a name it does not declare is refused (scenario 11)", %{tenant_id: t} do
      result =
        Validation.validate(%{after: [read_input("helth")]},
          tenant_id: t,
          pipeline: wrapper(t)
        )

      refute result.valid
      assert [error] = result.errors
      assert error.section == "after"
      assert error.node == "health-status"
      assert error.message =~ "input helth is not a parameter of this pipeline (declared: health)"
    end

    test "a read before the Continue is refused", %{tenant_id: t} do
      result =
        Validation.validate(%{before: [read_input("health", "early")]},
          tenant_id: t,
          pipeline: wrapper(t)
        )

      refute result.valid

      assert Enum.any?(
               result.errors,
               &(&1.node == "early" and
                   &1.message =~ "reads wrapper parameter health before the pipelines inside" and
                   &1.message =~ "once they have answered")
             )
    end

    test "Lua still reading provided is refused, naming input", %{tenant_id: t} do
      step = %{
        "id" => "old",
        "plugin" => "script",
        "settings" => %{"language" => "lua", "source" => "return json.encode(provided.health)"}
      }

      result = Validation.validate(%{after: [step]}, tenant_id: t, pipeline: wrapper(t))

      refute result.valid

      assert Enum.any?(
               result.errors,
               &(&1.node == "old" and &1.message =~ "Lua reads provided, which is now input")
             )
    end

    test "a call parameter is read before the Continue as before", %{tenant_id: t} do
      parameters = @health ++ [%{"name" => "region", "default" => "eu"}]

      result =
        Validation.validate(
          %{parameters: parameters, before: [read_input("region", "early", "request_headers")]},
          tenant_id: t,
          pipeline: wrapper(t)
        )

      assert result.valid
    end

    test "a wrapper with no wrapper parameters keeps variables as the channel (FR-026)", %{
      tenant_id: t
    } do
      read_var = %{
        read_input("health")
        | "settings" => %{
            "language" => "lua",
            "source" => "return json.encode(vars.health)",
            "targets" => [
              %{"output" => "body", "to" => %{"in" => "response_headers", "name" => "X-Health"}}
            ]
          }
      }

      result =
        Validation.validate(%{parameters: [], after: [read_var]},
          tenant_id: t,
          pipeline: wrapper(t)
        )

      assert result.valid
    end
  end

  describe "an inner pipeline's writes" do
    test "a name no wrapper around it declares is refused (scenario 14)", %{tenant_id: t} do
      wrapper(t)

      result =
        Validation.validate(
          endpoint_attrs("orders-api · GET /health", "/orders-api/v1/health", [fill("helth")]),
          tenant_id: t
        )

      refute result.valid
      assert [error] = result.errors
      assert error.node == "fill-helth"

      assert error.message =~
               "no pipeline that may wrap this one has a wrapper parameter helth, so nothing reads it"
    end

    test "a call parameter of a wrapper is not a name to write", %{tenant_id: t} do
      wrapper(t, %{parameters: [%{"name" => "health", "kind" => "call"}], after: []})

      result =
        Validation.validate(
          endpoint_attrs("orders-api · GET /health", "/orders-api/v1/health", [fill("health")]),
          tenant_id: t
        )

      refute result.valid
      assert Enum.any?(result.errors, &(&1.message =~ "has a wrapper parameter health"))
    end

    test "a name a wrapper that only may match declares is accepted", %{tenant_id: t} do
      wrapper(t)

      attrs =
        endpoint_attrs("stock-api · health", "/x", [fill("health")])
        |> Map.put(:conditions, [method("GET"), path("regex", "^/stock.*/health$")])

      assert Validation.validate(attrs, tenant_id: t).valid
    end

    test "a write after the response head reached the wrapper is refused (scenario 17)", %{
      tenant_id: t
    } do
      wrapper(t)

      from_body = %{
        "id" => "from-body",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => "return json.decode(res.body)",
          "targets" => [%{"output" => "body", "to" => %{"in" => "wrapper", "name" => "health"}}]
        }
      }

      attrs =
        endpoint_attrs("orders-api · GET /health", "/orders-api/v1/health", [])
        |> Map.put(:after, [from_body])

      result = Validation.validate(attrs, tenant_id: t)

      refute result.valid

      assert Enum.any?(
               result.errors,
               &(&1.node == "from-body" and
                   &1.message =~ "writes wrapper parameter health after the response head")
             )
    end
  end

  describe "a Call to a wrapper" do
    test "passing a wrapper parameter is refused: the pipelines inside fill it", %{tenant_id: t} do
      w = wrapper(t)

      result =
        Validation.validate(
          %{
            name: "example · caller",
            host_pattern: "api.example.com",
            before: [call("check", w.id, ["health"])],
            implementation: [@continue]
          },
          tenant_id: t
        )

      refute result.valid
      assert [error] = result.errors
      assert error.node == "check"

      assert error.message =~
               "health is a wrapper parameter of platform · health (#{w.id}): the pipelines " <>
                 "inside it fill it, not a caller"
    end

    test "passing another name names that it declares no call parameters", %{tenant_id: t} do
      w = wrapper(t)

      result =
        Validation.validate(
          %{
            name: "example · caller",
            host_pattern: "api.example.com",
            before: [call("check", w.id, ["region"])],
            implementation: [@continue]
          },
          tenant_id: t
        )

      refute result.valid
      assert [error] = result.errors

      assert error.message =~
               "takes no parameter region (it declares no call parameters, only wrapper " <>
                 "parameters)"
    end

    test "passing nothing is accepted: a required wrapper parameter is no call's", %{
      tenant_id: t
    } do
      w = wrapper(t)

      result =
        Validation.validate(
          %{
            name: "example · caller",
            host_pattern: "api.example.com",
            before: [call("check", w.id, [])],
            implementation: [@continue]
          },
          tenant_id: t
        )

      assert result.valid
      refute Enum.any?(result.warnings, &(&1 =~ "is required by"))
    end
  end

  describe "warnings" do
    test "an endpoint that matches and does not fill a required one (scenario 12)", %{
      tenant_id: t
    } do
      w = wrapper(t)

      result =
        Validation.validate(
          endpoint_attrs("stock-api · GET /health", "/stock-api/v1/health", []),
          tenant_id: t
        )

      assert result.valid

      assert Enum.any?(
               result.warnings,
               &(&1 =~
                   "platform · health (#{w.id}) has a required wrapper parameter health, and " <>
                     "this pipeline does not fill it: it reads as missing there")
             )
    end

    test "the wrapper's save names each endpoint that matches and does not fill (scenario 13)",
         %{tenant_id: t} do
      w = wrapper(t)
      endpoint(t, "orders-api · GET /health", "/orders-api/v1/health", [fill("health")])
      stock = endpoint(t, "stock-api · GET /health", "/stock-api/v1/health", [])

      result = Validation.validate(%{after: [read_input("health")]}, tenant_id: t, pipeline: w)

      assert result.valid

      assert Enum.any?(
               result.warnings,
               &(&1 =~
                   "stock-api · GET /health (#{stock.id}) matches this pipeline and does not " <>
                     "fill wrapper parameter health")
             )

      refute Enum.any?(result.warnings, &(&1 =~ "orders-api"))
    end

    test "a catch-all or a may-match endpoint is not warned about (Q5, Q9)", %{tenant_id: t} do
      w = wrapper(t)

      insert_pipeline(%{
        tenant_id: t,
        name: "not found",
        host_pattern: @host,
        priority: 900,
        conditions: [],
        before: [],
        implementation: [respond("nf")],
        after: []
      })

      result = Validation.validate(%{after: [read_input("health")]}, tenant_id: t, pipeline: w)

      assert result.valid
      refute Enum.any?(result.warnings, &(&1 =~ "not found"))
    end

    test "two wrappers declaring one name as different types", %{tenant_id: t} do
      wrapper(t)

      wrapper(t, %{
        name: "edge · health",
        priority: 40,
        parameters: [%{"name" => "health", "type" => "text", "kind" => "wrapper"}],
        after: [read_input("health", "platform-status")]
      })

      result =
        Validation.validate(
          endpoint_attrs("orders-api · GET /health", "/orders-api/v1/health", [fill("health")]),
          tenant_id: t
        )

      assert result.valid

      assert Enum.any?(
               result.warnings,
               &(&1 =~ "wrapper parameter health is declared as" and &1 =~ "json" and
                   &1 =~ "text")
             )
    end
  end
end
