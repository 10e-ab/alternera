defmodule ReactiveProxy.Mcp.PipelinesToolsTest do
  @moduledoc """
  Pipelines replaced routing rules without a compatibility layer, so the MCP
  surface carries only the new tool names, `create_pipeline` and
  `update_pipeline` take the sections (`on_receive`, `on_send`,
  `on_error`) and `deadline_ms`, and the create description names every
  installed plugin.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Mcp.PipelinesTools
  alias ReactiveProxy.Settings.Defaults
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
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]}
  }

  test "the tool list has every new name and no old one" do
    names = tool_names()
    assert @new -- names == []
    assert Enum.filter(@old, &(&1 in names)) == []
  end

  test "the create description names every shipped plugin" do
    description = Ash.Resource.Info.action(PipelinesTools, :create_pipeline).description

    for plugin <- ReactiveProxy.Plugins.shipped() do
      id = plugin.__plugin__().id
      assert description =~ "- #{id}:", "create_pipeline does not describe the #{id} plugin"
    end
  end

  test "create_pipeline and update_pipeline take sections and the deadline" do
    tenant = TestHelpers.create_tenant()

    assert {:ok, %{id: id}} =
             run(
               :create_pipeline,
               %{name: "mcp", host_pattern: "api.example.com", on_receive: [@header_step]},
               tenant
             )

    assert {:ok,
            %{
              on_receive: [%{"plugin" => "rewrite"}],
              on_send: [],
              on_error: [],
              deadline_ms: 10_000,
              body_max_bytes: nil,
              over_limit: "refuse"
            }} = run(:get_pipeline, %{pipeline_id: id}, tenant)

    timeout = %{"plugin" => "configuration", "settings" => %{"timeout_ms" => 30_000}}
    continue = Map.put(@header_step, "on_error", "continue")

    assert {:ok, _} =
             run(
               :update_pipeline,
               %{
                 pipeline_id: id,
                 on_receive: [timeout, @header_step],
                 on_send: [continue],
                 deadline_ms: 3_000,
                 body_max_bytes: 4_194_304,
                 over_limit: "bypass"
               },
               tenant
             )

    assert {:ok,
            %{
              on_receive: [%{"plugin" => "configuration"}, %{"plugin" => "rewrite"}],
              on_send: [%{"plugin" => "rewrite", "on_error" => "continue"}],
              deadline_ms: 3_000,
              body_max_bytes: 4_194_304,
              over_limit: "bypass"
            }} = run(:get_pipeline, %{pipeline_id: id}, tenant)
  end

  test "a step whose settings carry a direction is the tool's error" do
    tenant = TestHelpers.create_tenant()
    old = put_in(@header_step, ["settings", "direction"], "request")

    assert {:error, error} =
             run(
               :create_pipeline,
               %{name: "old shape", host_pattern: "x.test", on_receive: [old]},
               tenant
             )

    assert inspect(error) =~ "settings take no direction"
  end

  test "steps created without ids get defaults, and keep them when sent back without" do
    tenant = TestHelpers.create_tenant()

    append = %{"plugin" => "transform", "settings" => %{"actions" => []}}

    assert {:ok, %{id: id}} =
             run(
               :create_pipeline,
               %{
                 name: "named",
                 host_pattern: "named.test",
                 on_receive: [@header_step, append],
                 on_send: [append]
               },
               tenant
             )

    # Numbered across the pipeline, On receive before On send.
    assert {:ok, %{on_receive: request, on_send: response}} =
             run(:get_pipeline, %{pipeline_id: id}, tenant)

    assert Enum.map(request, & &1["id"]) == ["rewrite-1", "transform-1"]
    assert Enum.map(response, & &1["id"]) == ["transform-2"]

    assert {:ok, _} =
             run(:update_pipeline, %{pipeline_id: id, on_receive: [append, @header_step]}, tenant)

    assert {:ok, %{on_receive: request, on_send: response}} =
             run(:get_pipeline, %{pipeline_id: id}, tenant)

    assert Enum.map(request, & &1["id"]) == ["transform-1", "rewrite-1"]
    assert Enum.map(response, & &1["id"]) == ["transform-2"]

    assert {:ok, %{pipelines: [listed]}} = run(:list_pipelines, %{}, tenant)
    assert [first | _] = listed.on_receive
    assert first =~ "transform-1 (transform): "
    assert [response_label] = listed.on_send
    assert response_label =~ "transform-2 (transform): "
  end

  test "a step's description is stored and read back; an invalid one is the tool's error" do
    tenant = TestHelpers.create_tenant()
    described = Map.put(@header_step, "description", "Adds the header")

    assert {:ok, %{id: id}} =
             run(
               :create_pipeline,
               %{name: "described", host_pattern: "described.test", on_receive: [described]},
               tenant
             )

    assert {:ok, %{on_receive: [%{"id" => "rewrite-1", "description" => "Adds the header"}]}} =
             run(:get_pipeline, %{pipeline_id: id}, tenant)

    too_long = Map.put(@header_step, "description", String.duplicate("a", 501))

    assert {:error, error} =
             run(
               :create_pipeline,
               %{name: "too long", host_pattern: "x.test", on_receive: [too_long]},
               tenant
             )

    assert inspect(error) =~
             "on_receive step on_receive/0: description is longer than 500 characters"
  end

  test "a step's enabled is stored, documented and marked in the list; a non-boolean is the tool's error" do
    tenant = TestHelpers.create_tenant()

    description = Ash.Resource.Info.action(PipelinesTools, :create_pipeline).description
    assert description =~ ~s("enabled": false)

    assert {:ok, %{id: id}} =
             run(
               :create_pipeline,
               %{
                 name: "half off",
                 host_pattern: "off.test",
                 on_receive: [Map.put(@header_step, "enabled", false), @header_step]
               },
               tenant
             )

    assert {:ok, %{on_receive: [%{"id" => "rewrite-1", "enabled" => false}, second]}} =
             run(:get_pipeline, %{pipeline_id: id}, tenant)

    refute Map.has_key?(second, "enabled")

    assert {:ok, %{pipelines: [listed]}} = run(:list_pipelines, %{}, tenant)
    assert [first, other] = listed.on_receive
    assert first =~ ~r/^rewrite-1 \(rewrite\): .* \[disabled\]$/
    refute other =~ "[disabled]"

    assert {:error, error} =
             run(
               :update_pipeline,
               %{pipeline_id: id, on_receive: [Map.put(@header_step, "enabled", "off")]},
               tenant
             )

    assert inspect(error) =~ "on_receive step on_receive/0: enabled must be true or false"
  end

  test "a step id that is not a slug is the tool's error" do
    tenant = TestHelpers.create_tenant()
    bad = Map.put(@header_step, "id", "Not OK")

    assert {:error, error} =
             run(
               :create_pipeline,
               %{name: "bad name", host_pattern: "x.test", on_receive: [bad]},
               tenant
             )

    assert inspect(error) =~ "on_receive step"
    assert inspect(error) =~ "Not OK"
  end

  test "a refused step comes back as the tool's error, naming the step" do
    tenant = TestHelpers.create_tenant()
    bad = %{"plugin" => "nope", "settings" => %{}}

    assert {:error, error} =
             run(
               :create_pipeline,
               %{name: "bad", host_pattern: "x.test", on_send: [bad]},
               tenant
             )

    assert inspect(error) =~ "on_send step on_send/0"
  end

  test "create_pipeline and update_pipeline take labels, and get_pipeline returns them" do
    tenant = TestHelpers.create_tenant()

    assert {:ok, %{id: id, labels: %{"team" => "payments"}}} =
             run(
               :create_pipeline,
               %{
                 name: "labelled",
                 host_pattern: "api.example.com",
                 labels: %{"team" => "payments"}
               },
               tenant
             )

    assert {:ok, %{labels: %{"team" => "payments"}}} =
             run(:get_pipeline, %{pipeline_id: id}, tenant)

    assert {:ok, %{labels: %{"team" => "search", "env" => "staging"}}} =
             run(
               :update_pipeline,
               %{pipeline_id: id, labels: %{"team" => "search", "env" => "staging"}},
               tenant
             )

    # Leaving labels out of an update keeps them.
    assert {:ok, %{labels: %{"team" => "search", "env" => "staging"}}} =
             run(:update_pipeline, %{pipeline_id: id, priority: 50}, tenant)

    {:ok, stored} =
      Ash.get(ReactiveProxy.Pipelines.Pipeline, id, authorize?: false, tenant: tenant.id)

    assert stored.labels == %{"team" => "search", "env" => "staging"}
  end

  test "compare_versions accepts the pipeline resource type" do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    {:ok, %{id: id}} =
      run(:create_pipeline, %{name: "versioned", host_pattern: "v.example.com"}, tenant)

    {:ok, _} = run(:update_pipeline, %{pipeline_id: id, priority: 42}, tenant)

    version_tool = fn action, args ->
      ReactiveProxy.Mcp.VersionTools
      |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
      |> Ash.run_action()
    end

    assert {:ok, %{versions: versions}} =
             version_tool.(:list_pipeline_versions, %{pipeline_id: id})

    assert [newer, older | _] = versions

    assert {:ok, %{version_a: %{id: a}, version_b: %{id: b}}} =
             version_tool.(:compare_versions, %{
               version_a_id: older.id,
               version_b_id: newer.id,
               resource_type: "pipeline"
             })

    assert {a, b} == {older.id, newer.id}

    assert {:error, error} =
             version_tool.(:compare_versions, %{
               version_a_id: older.id,
               version_b_id: newer.id,
               resource_type: "rule"
             })

    assert inspect(error) =~ "pipeline"
  end

  test "update_tenant_retention takes pipeline_executions_retention" do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)
    {min, _max} = Defaults.retention_bounds(:week)
    value = if tenant.pipeline_executions_retention == min, do: min + 1, else: min

    assert {:ok, _} =
             ReactiveProxy.Mcp.SettingsTools
             |> Ash.ActionInput.for_action(
               :update_tenant_retention,
               %{pipeline_executions_retention: value},
               actor: actor,
               tenant: tenant.id
             )
             |> Ash.run_action()

    {:ok, stored} = Ash.get(ReactiveProxy.Accounts.Tenant, tenant.id, authorize?: false)
    assert stored.pipeline_executions_retention == value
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

      assert created.on_receive == []
      assert created.on_send == []
      assert created.on_error == []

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
