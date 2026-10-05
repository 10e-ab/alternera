defmodule ReactiveProxy.Mcp.PipelinesToolsTest do
  @moduledoc """
  Pipelines replaced routing rules without a compatibility layer, so the MCP
  surface carries only the new tool names, `create_pipeline` and
  `update_pipeline` take `steps`, and the create description names every
  installed plugin.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Mcp.PipelinesTools
  alias ReactiveProxy.TestHelpers

  @new ~w(
    list_pipelines get_pipeline create_pipeline update_pipeline delete_pipeline
    export_pipeline list_pipeline_versions list_pipeline_executions
    search_pipeline_executions compile_pipelines activate_compiled_pipelines
    deactivate_compiled_pipelines get_pipelines_compilation_status
    create_pipeline_from_exchange
  )a

  @old ~w(
    list_rules get_rule create_rule update_rule delete_rule export_rule
    list_rule_versions list_rule_executions search_rule_executions compile_rules
    set_active_rule_version deactivate_rules get_compilation_status
  )a

  defp tool_names, do: ReactiveProxy.Mcp |> AshAi.Info.tools() |> Enum.map(& &1.name)

  defp run(action, args, tenant) do
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    PipelinesTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  @header_step %{
    "plugin" => "request_transform",
    "settings" => %{"transformations" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]}
  }

  test "the tool list has every new name and no old one" do
    names = tool_names()
    assert @new -- names == []
    assert Enum.filter(@old, &(&1 in names)) == []
  end

  test "the create description names every installed plugin" do
    description = Ash.Resource.Info.action(PipelinesTools, :create_pipeline).description

    for plugin <- ReactiveProxy.Plugins.all() do
      id = plugin.__plugin__().id
      assert description =~ "- #{id}:", "create_pipeline does not describe the #{id} plugin"
    end
  end

  test "create_pipeline and update_pipeline take steps" do
    tenant = TestHelpers.create_tenant()

    assert {:ok, %{id: id}} =
             run(
               :create_pipeline,
               %{name: "mcp", host_pattern: "api.example.com", steps: [@header_step]},
               tenant
             )

    assert {:ok, %{steps: [%{"plugin" => "request_transform"}]}} =
             run(:get_pipeline, %{pipeline_id: id}, tenant)

    timeout = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 30_000}}

    assert {:ok, _} =
             run(:update_pipeline, %{pipeline_id: id, steps: [timeout, @header_step]}, tenant)

    assert {:ok, %{steps: [%{"plugin" => "configuration"}, %{"plugin" => "request_transform"}]}} =
             run(:get_pipeline, %{pipeline_id: id}, tenant)
  end

  test "a refused step comes back as the tool's error, naming the step" do
    tenant = TestHelpers.create_tenant()
    bad = %{"plugin" => "nope", "settings" => %{}}

    assert {:error, error} =
             run(:create_pipeline, %{name: "bad", host_pattern: "x.test", steps: [bad]}, tenant)

    assert inspect(error) =~ "step 1"
  end

  describe "create_pipeline_from_exchange" do
    defp exchange!(tenant) do
      ReactiveProxy.Proxy.HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://api.example.com/orders?page=2",
        request_headers: %{"host" => "api.example.com"},
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    test "creates the pipeline the exchange suggests" do
      tenant = TestHelpers.create_tenant()
      exchange = exchange!(tenant)

      assert {:ok,
              %{name: "GET api.example.com/orders", host_pattern: "api.example.com"} = created} =
               run(:create_pipeline_from_exchange, %{exchange_id: exchange.id}, tenant)

      assert [%{"type" => "method"}, %{"type" => "path", "pattern" => "/orders"}] =
               created.conditions

      assert created.steps == []

      {:ok, stored} =
        Ash.get(ReactiveProxy.Pipelines.Pipeline, created.id,
          authorize?: false,
          tenant: tenant.id
        )

      assert stored.source_exchange_id == exchange.id
    end

    test "an unknown exchange is the tool's error" do
      tenant = TestHelpers.create_tenant()

      assert {:error, error} =
               run(:create_pipeline_from_exchange, %{exchange_id: Ecto.UUID.generate()}, tenant)

      assert inspect(error) =~ "Exchange not found"
    end

    test "a test_admin may not create pipelines" do
      tenant = TestHelpers.create_tenant()
      exchange = exchange!(tenant)
      actor = TestHelpers.member_with_key(tenant, :test_admin)

      assert {:error, _} =
               PipelinesTools
               |> Ash.ActionInput.for_action(
                 :create_pipeline_from_exchange,
                 %{exchange_id: exchange.id},
                 actor: actor,
                 tenant: tenant.id
               )
               |> Ash.run_action()
    end
  end
end
