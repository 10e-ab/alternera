defmodule AlterneraProxy.Pipelines.PluginSettingsFillTest do
  @moduledoc """
  A Configuration step's `plugins` key sets other plugins' settings for the
  requests it matches: a step that leaves a configurable field empty runs
  with the value of the last Configuration step that ran before it
  (`Pipelines.Runner.Fill`), and a required one still empty fails the step
  `not_configured`.
  """
  # async: false — the licence override is global.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantVarFixtures

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugins.Configuration

  setup do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)
    {:ok, tenant: create_tenant()}
  end

  defp configure(plugins),
    do: %{"id" => "settings", "plugin" => "configuration", "settings" => %{"plugins" => plugins}}

  @respond %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => "201"}}

  defp request(tenant),
    do: %{
      method: "GET",
      host: "h",
      url: "http://h/orders",
      path: "/orders",
      headers: %{},
      id: "exch-1",
      tenant_id: tenant.id
    }

  defp pipeline(tenant, id, sections) do
    %{id: id, name: id, tenant_id: tenant.id, priority: 100}
    |> Map.merge(
      Runner.prepare(Map.put_new(sections, :continue, false), %{
        tenant_id: tenant.id,
        pipeline_id: id,
        pipeline_name: id
      })
    )
  end

  defp cascade(tenant, pipelines) do
    {request, applied} =
      Enum.reduce_while(pipelines, {request(tenant), []}, fn pipeline, {request, applied} ->
        {next, one, continue?} = Runner.cascade_step(pipeline, request)
        acc = {next, applied ++ [one]}
        if continue?, do: {:cont, acc}, else: {:halt, acc}
      end)

    {request, _applied} = Runner.finish_cascade(request, applied)
    Map.get(request, :pipeline_result)
  end

  describe "the fill" do
    test "a step's empty field takes the Configuration step's value", ctx do
      result =
        cascade(ctx.tenant, [
          pipeline(ctx.tenant, "p", %{
            on_receive: [configure(%{"respond" => %{"body" => "from configuration"}}), @respond]
          })
        ])

      assert %{status: :respond, answer: %{status: 201, body: "from configuration"}} = result
    end

    test "the step's own value wins over the Configuration step's", ctx do
      respond = put_in(@respond, ["settings", "body"], "own")

      result =
        cascade(ctx.tenant, [
          pipeline(ctx.tenant, "p", %{
            on_receive: [configure(%{"respond" => %{"body" => "from configuration"}}), respond]
          })
        ])

      assert %{answer: %{body: "own"}} = result
    end

    test "the inner pipeline's value wins, key by key", ctx do
      outer =
        pipeline(ctx.tenant, "outer", %{
          on_receive: [
            configure(%{"respond" => %{"body" => "outer", "content_type" => "text/plain"}})
          ],
          continue: true
        })

      inner =
        pipeline(ctx.tenant, "inner", %{
          on_receive: [configure(%{"respond" => %{"body" => "inner"}}), @respond]
        })

      assert %{answer: %{body: "inner", content_type: "text/plain"}} =
               cascade(ctx.tenant, [outer, inner])
    end

    test "a step before the Configuration step is not filled", ctx do
      result =
        cascade(ctx.tenant, [
          pipeline(ctx.tenant, "p", %{
            on_receive: [@respond, configure(%{"respond" => %{"body" => "late"}})]
          })
        ])

      assert %{answer: %{body: body}} = result
      refute body == "late"
    end

    test "a value references the tenant's variables", ctx do
      create_variable(ctx.tenant.id, "GREETING", "hello")

      result =
        cascade(ctx.tenant, [
          pipeline(ctx.tenant, "p", %{
            on_receive: [configure(%{"respond" => %{"body" => "{{GREETING}}"}}), @respond]
          })
        ])

      assert %{answer: %{body: "hello"}} = result
    end
  end

  describe "not_configured" do
    @limit %{"id" => "limit", "plugin" => "rate_limit", "settings" => %{"per_seconds" => 1}}

    test "a required field nothing fills fails the step", ctx do
      result = cascade(ctx.tenant, [pipeline(ctx.tenant, "p", %{on_receive: [@limit]})])

      assert %{status: :error, error: error} = result
      assert error.type == "not_configured"
      assert error.message =~ "Rate limit needs requests"
    end

    test "a Configuration step that fills it lets the step run", ctx do
      result =
        cascade(ctx.tenant, [
          pipeline(ctx.tenant, "p", %{
            on_receive: [configure(%{"rate_limit" => %{"requests" => 1000}}), @limit],
            continue: true
          })
        ])

      refute match?(%{status: :error}, result)
    end
  end

  describe "the plugins key" do
    test "refuses a field that is not configurable, an unknown plugin and a ${…}" do
      assert {:error, messages} =
               Configuration.init(%{
                 "plugins" => %{
                   "set" => %{"values" => []},
                   "script" => %{"source" => "x"},
                   "no_such_plugin" => %{"a" => 1},
                   "respond" => %{"body" => "${path}"}
                 }
               })

      assert Enum.any?(messages, &(&1 =~ "plugins.script.source: not a setting"))
      assert Enum.any?(messages, &(&1 =~ "no plugin no_such_plugin"))
      assert Enum.any?(messages, &(&1 =~ "plugins.respond.body: holds a ${…} template"))
    end

    test "refuses a ${…} inside a list value" do
      headers = [%{"name" => "X-Path", "value" => "${path}"}]

      assert {:error, [message]} =
               Configuration.init(%{"plugins" => %{"respond" => %{"headers" => headers}}})

      assert message =~ "plugins.respond.headers: holds a ${…} template"
    end

    test "refuses Configuration's own settings" do
      assert {:error, [message]} =
               Configuration.init(%{"plugins" => %{"configuration" => %{"timeout_ms" => 1}}})

      assert message =~ "does not set Configuration's own settings"
    end

    test "checks a value against its field" do
      assert {:error, [message]} =
               Configuration.init(%{"plugins" => %{"rate_limit" => %{"requests" => "many"}}})

      assert message =~ "plugins.rate_limit.requests: is a whole number"

      assert {:ok, %{plugin_settings: %{"rate_limit" => %{"requests" => 5}}}} =
               Configuration.init(%{"plugins" => %{"rate_limit" => %{"requests" => "5"}}})
    end

    test "lists its values with the kind each field allows" do
      settings = %{"plugins" => %{"respond" => %{"body" => "{{A}}"}}}
      assert {"{{A}}", :plain} in Configuration.templates(settings)
    end

    test "lists the texts inside a list value too, so their references are checked" do
      headers = [%{"name" => "X-Key", "value" => "{{secret.KEY}}"}]
      settings = %{"plugins" => %{"respond" => %{"headers" => headers}}}

      texts = Enum.map(Configuration.templates(settings), &elem(&1, 0))
      assert "{{secret.KEY}}" in texts
      assert "X-Key" in texts
    end
  end

  test "merge_directives merges plugin_settings per plugin and per key" do
    assert %{plugin_settings: %{"a" => %{"x" => 2, "y" => 1}, "b" => %{"z" => 3}}} =
             Runner.merge_directives([
               %{plugin_settings: %{"a" => %{"x" => 1, "y" => 1}}},
               %{plugin_settings: %{"a" => %{"x" => 2}, "b" => %{"z" => 3}}}
             ])
  end
end
