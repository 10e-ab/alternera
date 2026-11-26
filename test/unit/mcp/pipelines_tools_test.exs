defmodule AlterneraProxy.Mcp.PipelinesToolsTest do
  @moduledoc """
  Pipelines replaced routing rules without a compatibility layer, so the MCP
  surface carries only the new tool names, `create_pipeline` and
  `update_pipeline` take the sections, `on_error` and `deadline_ms`, and the
  create description names every installed plugin.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.PipelineGuide
  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Pipelines.StepKinds
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.TestHelpers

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

  defp tool_names, do: AlterneraProxy.Mcp |> AshAi.Info.tools() |> Enum.map(& &1.name)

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

  @upstream %{"id" => "upstream", "type" => "upstream"}

  test "the tool list has every new name and no old one" do
    names = tool_names()
    assert @new -- names == []
    assert Enum.filter(@old, &(&1 in names)) == []
  end

  test "the pipeline guide names every shipped plugin" do
    guide = PipelineGuide.format()

    for plugin <- StepKinds.shipped() do
      id = StepKinds.meta(plugin).id
      assert guide =~ "- #{id}:", "get_pipeline_guide does not describe the #{id} plugin"
    end
  end

  test "create_pipeline and update_pipeline take the sections and the deadline" do
    tenant = TestHelpers.create_tenant()

    assert {:ok, %{id: id}} =
             run(
               :create_pipeline,
               %{
                 name: "mcp",
                 host_pattern: "api.example.com",
                 before: [@header_step],
                 implementation: [@upstream]
               },
               tenant
             )

    assert {:ok,
            %{
              before: [%{"plugin" => "rewrite"}],
              implementation: [%{"type" => "upstream"}],
              after: [],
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
                 before: [timeout, @header_step],
                 implementation: [@upstream],
                 after: [continue],
                 deadline_ms: 3_000,
                 body_max_bytes: 4_194_304,
                 over_limit: "bypass"
               },
               tenant
             )

    assert {:ok,
            %{
              before: [%{"plugin" => "configuration"}, %{"plugin" => "rewrite"}],
              implementation: [%{"type" => "upstream"}],
              after: [%{"plugin" => "rewrite", "on_error" => "continue"}],
              deadline_ms: 3_000,
              body_max_bytes: 4_194_304,
              over_limit: "bypass"
            }} = run(:get_pipeline, %{pipeline_id: id}, tenant)
  end

  # The step ids of a pipeline's sections, top to bottom.
  defp ids(pipeline),
    do: Enum.map(pipeline.before ++ pipeline.implementation ++ pipeline.after, & &1["id"])

  test "a step whose settings carry a direction is the tool's error" do
    tenant = TestHelpers.create_tenant()
    old = put_in(@header_step, ["settings", "direction"], "request")

    assert {:error, error} =
             run(
               :create_pipeline,
               %{name: "old shape", host_pattern: "x.test", implementation: [old]},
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
                 before: [@header_step, append],
                 implementation: [@upstream],
                 after: [append]
               },
               tenant
             )

    # Numbered across the pipeline, top to bottom.
    assert {:ok, got} = run(:get_pipeline, %{pipeline_id: id}, tenant)
    assert ids(got) == ["rewrite-1", "transform-1", "upstream", "transform-2"]

    # Before is sent whole; its steps swap places.
    assert {:ok, _} =
             run(
               :update_pipeline,
               %{pipeline_id: id, before: [append, @header_step]},
               tenant
             )

    assert {:ok, got} = run(:get_pipeline, %{pipeline_id: id}, tenant)
    assert ids(got) == ["transform-1", "rewrite-1", "upstream", "transform-2"]

    assert {:ok, %{pipelines: [listed]}} = run(:list_pipelines, %{detail: true}, tenant)
    assert listed.pivot == "upstream"
    assert [first, _rewrite] = listed.before
    assert [_pivot] = listed.implementation
    assert [response_label] = listed.after
    assert first =~ "transform-1 (transform): "
    assert response_label =~ "transform-2 (transform): "

    # Without detail, a short row: the plugins and the step count.
    assert {:ok, %{pipelines: [short], count: 1, total: 1, truncated: false}} =
             run(:list_pipelines, %{}, tenant)

    assert %{steps: 4, plugins: ["rewrite", "transform", "upstream"]} = short
    refute Map.has_key?(short, :before)

    assert {:ok, %{total: 0}} = run(:list_pipelines, %{private: true}, tenant)

    # A cut list says how many there are.
    assert {:ok, _} =
             run(
               :create_pipeline,
               %{name: "second", host_pattern: "second.test", implementation: [@header_step]},
               tenant
             )

    assert {:ok, %{count: 1, total: 2, truncated: true}} =
             run(:list_pipelines, %{limit: 1}, tenant)
  end

  test "a step's description is stored and read back; an invalid one is the tool's error" do
    tenant = TestHelpers.create_tenant()
    described = Map.put(@header_step, "description", "Adds the header")

    assert {:ok, %{id: id}} =
             run(
               :create_pipeline,
               %{name: "described", host_pattern: "described.test", implementation: [described]},
               tenant
             )

    assert {:ok, %{implementation: [%{"id" => "rewrite-1", "description" => "Adds the header"}]}} =
             run(:get_pipeline, %{pipeline_id: id}, tenant)

    too_long = Map.put(@header_step, "description", String.duplicate("a", 501))

    assert {:error, error} =
             run(
               :create_pipeline,
               %{name: "too long", host_pattern: "x.test", implementation: [too_long]},
               tenant
             )

    assert inspect(error) =~
             "implementation step implementation/0: description is longer than 500 characters"
  end

  test "a step's enabled is stored, documented and marked in the list; a non-boolean is the tool's error" do
    tenant = TestHelpers.create_tenant()

    assert PipelineGuide.format() =~ ~s("enabled": false)

    assert {:ok, %{id: id}} =
             run(
               :create_pipeline,
               %{
                 name: "half off",
                 host_pattern: "off.test",
                 implementation: [Map.put(@header_step, "enabled", false), @header_step]
               },
               tenant
             )

    assert {:ok, %{implementation: [%{"id" => "rewrite-1", "enabled" => false}, second]}} =
             run(:get_pipeline, %{pipeline_id: id}, tenant)

    refute Map.has_key?(second, "enabled")

    assert {:ok, %{pipelines: [listed]}} = run(:list_pipelines, %{detail: true}, tenant)
    assert [first, other] = listed.implementation
    assert first =~ ~r/^rewrite-1 \(rewrite\): .* \[disabled\]$/
    refute other =~ "[disabled]"

    assert {:error, error} =
             run(
               :update_pipeline,
               %{pipeline_id: id, implementation: [Map.put(@header_step, "enabled", "off")]},
               tenant
             )

    assert inspect(error) =~ "implementation step implementation/0: enabled must be true or false"
  end

  test "a step id that is not a slug is the tool's error" do
    tenant = TestHelpers.create_tenant()
    bad = Map.put(@header_step, "id", "Not OK")

    assert {:error, error} =
             run(
               :create_pipeline,
               %{name: "bad name", host_pattern: "x.test", implementation: [bad]},
               tenant
             )

    assert inspect(error) =~ "implementation step"
    assert inspect(error) =~ "Not OK"
  end

  test "a refused step comes back as the tool's error, naming the step" do
    tenant = TestHelpers.create_tenant()
    bad = %{"plugin" => "nope", "settings" => %{}}

    assert {:error, error} =
             run(
               :create_pipeline,
               %{name: "bad", host_pattern: "x.test", implementation: [bad]},
               tenant
             )

    assert inspect(error) =~ "implementation step implementation/0"
  end

  test "list_pipelines' detail describes a directional step for its section's side" do
    tenant = TestHelpers.create_tenant()

    transform = fn id ->
      %{"id" => id, "plugin" => "transform", "settings" => %{"actions" => []}}
    end

    assert {:ok, %{id: _id}} =
             run(
               :create_pipeline,
               %{
                 name: "sided",
                 host_pattern: "sided.example.com",
                 before: [transform.("in")],
                 implementation: [@upstream],
                 after: [transform.("out")]
               },
               tenant
             )

    assert {:ok, %{pipelines: [row]}} = run(:list_pipelines, %{detail: true}, tenant)
    assert [before] = row.before
    assert [after_step] = row.after
    assert before =~ "request"
    assert after_step =~ "response"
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
      Ash.get(AlterneraProxy.Pipelines.Pipeline, id, authorize?: false, tenant: tenant.id)

    assert stored.labels == %{"team" => "search", "env" => "staging"}
  end

  test "compare_versions accepts the pipeline resource type" do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    {:ok, %{id: id}} =
      run(:create_pipeline, %{name: "versioned", host_pattern: "v.example.com"}, tenant)

    {:ok, _} = run(:update_pipeline, %{pipeline_id: id, priority: 42}, tenant)

    version_tool = fn action, args ->
      AlterneraProxy.Mcp.VersionTools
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
             AlterneraProxy.Mcp.SettingsTools
             |> Ash.ActionInput.for_action(
               :update_tenant_retention,
               %{pipeline_executions_retention: value},
               actor: actor,
               tenant: tenant.id
             )
             |> Ash.run_action()

    {:ok, stored} = Ash.get(AlterneraProxy.Accounts.Tenant, tenant.id, authorize?: false)
    assert stored.pipeline_executions_retention == value
  end

  describe "create_pipeline_from_exchange" do
    defp exchange!(tenant) do
      AlterneraProxy.Proxy.HttpExchange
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

      # The default sections: a forward-proxy exchange gets an Upstream
      # Implementation (the forward proxy's default is Upstream now, not Continue).
      assert created.before == []
      assert [%{"id" => "upstream", "type" => "upstream"}] = created.implementation
      assert created.after == []
      assert created.on_error == []

      {:ok, stored} =
        Ash.get(AlterneraProxy.Pipelines.Pipeline, created.id,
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
