defmodule ReactiveProxy.Pipelines.ValidationExpectsTest do
  @moduledoc """
  The save checks for a wrapper's expected values (spec 059 FR-020 to
  FR-024, scenarios 11 to 14 and 17), through `Pipelines.Validation` as
  the editor, the JSON:API and the MCP tools reach them:

    * the declaration (`expects`): only on a pipeline with a Continue, no
      default;
    * the wrapper may read `provided` only after its Continue and only the
      names it expects (scenario 11);
    * an inner pipeline may write only a name some wrapper that matches or
      may match it expects (scenario 14), and not from a step that runs
      after the response head reached the wrapper (scenario 17);
    * warnings: a wrapper names each endpoint that matches and does not
      provide a required value (scenario 13), an endpoint each wrapper
      that matches it and expects what it does not provide (scenario 12);
      "may match" is not warned about (Q5, Q9);
    * a wrapper with no expectations behaves as before (FR-026).
  """
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias ReactiveProxy.Pipelines.Validation

  @host "health.example.com"
  @continue %{"id" => "next", "plugin" => "continue"}
  @health [%{"name" => "health", "required" => true, "type" => "json"}]

  setup do
    tenant = ReactiveProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp path(operator, pattern),
    do: %{"type" => "path", "operator" => operator, "pattern" => pattern}

  defp method(value), do: %{"type" => "method", "operator" => "equals", "value" => value}

  defp respond(id),
    do: %{"id" => id, "plugin" => "respond", "settings" => %{"status" => 200, "body" => "ok"}}

  # A Script whose result goes to `provided.<name>`.
  defp provide(name, id \\ nil),
    do: %{
      "id" => id || "provide-#{name}",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return {ok = true}",
        "targets" => [%{"output" => "body", "to" => %{"in" => "provided", "name" => name}}]
      }
    }

  # An After script that reads `provided.<name>` into a response header.
  defp read_provided(name, id \\ "health-status"),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return json.encode(provided.#{name})",
        "targets" => [
          %{"output" => "body", "to" => %{"in" => "response_headers", "name" => "X-Health"}}
        ]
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
          expects: @health,
          before: [],
          implementation: [@continue],
          after: [read_provided("health")]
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
    test "is stored normalized on a wrapper", %{tenant_id: t} do
      assert [%{"name" => "health", "required" => true, "type" => "json"}] = wrapper(t).expects
    end

    test "is refused on a pipeline with no Continue", %{tenant_id: t} do
      result =
        Validation.validate(
          Map.put(endpoint_attrs("e", "/a/health", []), :expects, @health),
          tenant_id: t
        )

      refute result.valid
      assert Enum.any?(result.errors, &(&1.field == "expects" and &1.message =~ "Continue"))
    end

    test "an expected value takes no default", %{tenant_id: t} do
      result =
        Validation.validate(%{expects: [%{"name" => "health", "default" => "[]"}]},
          tenant_id: t,
          pipeline: wrapper(t)
        )

      refute result.valid
      assert Enum.any?(result.errors, &(&1.field == "expects" and &1.message =~ "default"))
    end
  end

  describe "the wrapper's reads" do
    test "a name it does not expect is refused (scenario 11)", %{tenant_id: t} do
      result =
        Validation.validate(%{after: [read_provided("helth")]},
          tenant_id: t,
          pipeline: wrapper(t)
        )

      refute result.valid
      assert [error] = result.errors
      assert error.section == "after"
      assert error.node == "health-status"
      assert error.message =~ "expects no value helth"
    end

    test "a read before the Continue is refused", %{tenant_id: t} do
      result =
        Validation.validate(%{before: [read_provided("health", "early")]},
          tenant_id: t,
          pipeline: wrapper(t)
        )

      refute result.valid

      assert Enum.any?(
               result.errors,
               &(&1.node == "early" and &1.message =~ "after the Continue")
             )
    end

    test "a read in a pipeline with no Continue is refused", %{tenant_id: t} do
      attrs =
        endpoint_attrs("e", "/a/health", [])
        |> Map.put(:after, [read_provided("health")])

      result = Validation.validate(attrs, tenant_id: t)

      refute result.valid
      assert Enum.any?(result.errors, &(&1.message =~ "provided"))
    end

    test "a wrapper with no expectations keeps variables as the channel (FR-026)", %{
      tenant_id: t
    } do
      read_var = %{
        read_provided("health")
        | "settings" => %{
            "language" => "lua",
            "source" => "return json.encode(vars.health)",
            "targets" => [
              %{"output" => "body", "to" => %{"in" => "response_headers", "name" => "X-Health"}}
            ]
          }
      }

      result =
        Validation.validate(%{expects: [], after: [read_var]}, tenant_id: t, pipeline: wrapper(t))

      assert result.valid
    end
  end

  describe "an inner pipeline's writes" do
    test "a name no wrapper around it expects is refused (scenario 14)", %{tenant_id: t} do
      wrapper(t)

      result =
        Validation.validate(
          endpoint_attrs("orders-api · GET /health", "/orders-api/v1/health", [
            provide("helth")
          ]),
          tenant_id: t
        )

      refute result.valid
      assert [error] = result.errors
      assert error.node == "provide-helth"
      assert error.message =~ "no pipeline that may wrap this one expects helth"
    end

    test "a name a wrapper that only may match expects is accepted", %{tenant_id: t} do
      wrapper(t)

      attrs =
        endpoint_attrs("stock-api · health", "/x", [provide("health")])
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
          "targets" => [%{"output" => "body", "to" => %{"in" => "provided", "name" => "health"}}]
        }
      }

      attrs =
        endpoint_attrs("orders-api · GET /health", "/orders-api/v1/health", [])
        |> Map.put(:after, [from_body])

      result = Validation.validate(attrs, tenant_id: t)

      refute result.valid
      assert Enum.any?(result.errors, &(&1.node == "from-body" and &1.message =~ "response"))
    end
  end

  describe "warnings" do
    test "an endpoint that matches and does not provide a required value (scenario 12)", %{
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
               &(&1 =~ "platform · health (#{w.id}) expects health" and
                   &1 =~ "does not provide it")
             )
    end

    test "the wrapper's save names each endpoint that matches and does not provide (scenario 13)",
         %{tenant_id: t} do
      w = wrapper(t)
      endpoint(t, "orders-api · GET /health", "/orders-api/v1/health", [provide("health")])
      stock = endpoint(t, "stock-api · GET /health", "/stock-api/v1/health", [])

      result = Validation.validate(%{after: [read_provided("health")]}, tenant_id: t, pipeline: w)

      assert result.valid
      assert Enum.any?(result.warnings, &(&1 =~ "stock-api · GET /health (#{stock.id})"))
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

      result = Validation.validate(%{after: [read_provided("health")]}, tenant_id: t, pipeline: w)

      assert result.valid
      refute Enum.any?(result.warnings, &(&1 =~ "not found"))
    end

    test "two wrappers expecting one name as different types", %{tenant_id: t} do
      wrapper(t)

      wrapper(t, %{
        name: "edge · health",
        priority: 40,
        expects: [%{"name" => "health", "type" => "text"}],
        after: [read_provided("health", "platform-status")]
      })

      result =
        Validation.validate(
          endpoint_attrs("orders-api · GET /health", "/orders-api/v1/health", [
            provide("health")
          ]),
          tenant_id: t
        )

      assert result.valid
      assert Enum.any?(result.warnings, &(&1 =~ "health" and &1 =~ "json" and &1 =~ "text"))
    end
  end
end
