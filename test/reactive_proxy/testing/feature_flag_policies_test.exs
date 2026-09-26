defmodule ReactiveProxy.Testing.FeatureFlagPoliciesTest do
  @moduledoc """
  Probes and Scenarios are unfinished features behind runtime flags
  (`ReactiveProxy.Features`). The resource policies keep them unreachable for
  every user-facing actor — a member, a super admin, a tenant (MCP) actor —
  while their flag is off, which is what covers JSON:API and MCP. The system
  actor stays exempt so internal callers keep working.
  """
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.{Scenario, ScenarioExecution, Test, TestExecution}

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")
    super_admin = create_user(%{is_super_admin: true})
    %{tenant: tenant, admin: admin, super_admin: super_admin}
  end

  defp create_probe(tenant, actor) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Probe #{System.unique_integer([:positive])}",
        type: :probe,
        status_code: 200,
        target_url: "https://api.example.com/health"
      },
      actor: actor,
      tenant: tenant.id
    )
    |> Ash.create()
  end

  defp create_mock(tenant) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Mock #{System.unique_integer([:positive])}",
        type: :mock,
        status_code: 200
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false)
  end

  # A test tenant's handful of rows; the scan is bounded by the tenant.
  defp read_executions(actor, tenant) do
    TestExecution
    |> Ash.Query.put_context(:unbounded_traffic_scan, "test: a fresh tenant's few rows")
    |> Ash.read!(actor: actor, tenant: tenant.id)
  end

  defp record_execution(tenant, test) do
    TestExecution
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        test_id: test.id,
        execution_type: test.type,
        execution_result: :success,
        match_type: :conditions
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_exchange(tenant) do
    ReactiveProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/1",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok": true}),
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_scenario(tenant, actor) do
    Scenario
    |> Ash.Changeset.for_create(
      :create,
      %{tenant_id: tenant.id, name: "Scenario #{System.unique_integer([:positive])}", steps: []},
      actor: actor,
      tenant: tenant.id
    )
    |> Ash.create()
  end

  defp create_execution(tenant, scenario) do
    ScenarioExecution
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        scenario_id: scenario.id,
        execution_result: :success,
        started_at: DateTime.utc_now(),
        step_results: [],
        steps_total: 0,
        steps_passed: 0,
        steps_failed: 0,
        steps_skipped: 0
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false)
  end

  describe "Test probes with the probes flag off" do
    setup do
      set_feature_flag(:probes_enabled, false)
      :ok
    end

    test "a member, a super admin and a tenant actor cannot create one", ctx do
      for actor <- [ctx.admin, ctx.super_admin, ctx.tenant] do
        assert {:error, %Ash.Error.Forbidden{}} = create_probe(ctx.tenant, actor)
      end
    end

    test "create_from_exchange refuses type probe but still makes a mock", ctx do
      exchange = create_exchange(ctx.tenant)

      from_exchange = fn type ->
        Test
        |> Ash.Changeset.for_create(
          :create_from_exchange,
          %{exchange_id: exchange.id, type: type},
          actor: ctx.admin,
          tenant: ctx.tenant.id
        )
        |> Ash.create()
      end

      assert {:error, %Ash.Error.Forbidden{}} = from_exchange.(:probe)
      assert {:ok, %{type: :mock}} = from_exchange.(:mock)
    end

    test "an update cannot turn a mock into a probe", ctx do
      mock = create_mock(ctx.tenant)

      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.update(mock, %{type: :probe, target_url: "https://x.example.com"},
                 actor: ctx.admin,
                 tenant: ctx.tenant.id
               )
    end

    test "a probe left over from before can still be disabled", ctx do
      set_feature_flag(:probes_enabled, true)
      {:ok, probe} = create_probe(ctx.tenant, ctx.admin)
      set_feature_flag(:probes_enabled, false)

      assert {:ok, %{enabled: false}} =
               Ash.update(probe, %{enabled: false}, actor: ctx.admin, tenant: ctx.tenant.id)
    end

    test "the system actor is exempt", ctx do
      assert {:ok, %{type: :probe}} = create_probe(ctx.tenant, ReactiveProxy.SystemActor.new())
    end

    test "leftover probes and their executions are invisible to user-facing readers", ctx do
      {:ok, probe} = create_probe(ctx.tenant, ReactiveProxy.SystemActor.new())
      mock = create_mock(ctx.tenant)
      record_execution(ctx.tenant, probe)
      record_execution(ctx.tenant, mock)

      for actor <- [ctx.admin, ctx.super_admin, ctx.tenant] do
        tests = Ash.read!(Test, actor: actor, tenant: ctx.tenant.id)
        assert Enum.map(tests, & &1.id) == [mock.id]

        executions = read_executions(actor, ctx.tenant)
        assert Enum.map(executions, & &1.execution_type) == [:mock]
      end

      system = ReactiveProxy.SystemActor.new()
      assert length(Ash.read!(Test, actor: system, tenant: ctx.tenant.id)) == 2
      assert length(read_executions(system, ctx.tenant)) == 2
    end
  end

  test "with the probes flag on, probes and their executions are readable", ctx do
    set_feature_flag(:probes_enabled, true)
    {:ok, probe} = create_probe(ctx.tenant, ctx.admin)
    record_execution(ctx.tenant, probe)

    assert [%{type: :probe}] = Ash.read!(Test, actor: ctx.admin, tenant: ctx.tenant.id)

    assert [%{execution_type: :probe}] =
             read_executions(ctx.admin, ctx.tenant)
  end

  test "with the probes flag on, a member creates a probe", ctx do
    set_feature_flag(:probes_enabled, true)
    assert {:ok, %{type: :probe}} = create_probe(ctx.tenant, ctx.admin)
  end

  describe "Scenario and ScenarioExecution with the scenarios flag off" do
    setup ctx do
      set_feature_flag(:scenarios_enabled, true)
      {:ok, scenario} = create_scenario(ctx.tenant, ctx.admin)
      create_execution(ctx.tenant, scenario)
      set_feature_flag(:scenarios_enabled, false)
      %{scenario: scenario}
    end

    test "no user-facing actor can create a scenario", ctx do
      for actor <- [ctx.admin, ctx.super_admin, ctx.tenant] do
        assert {:error, %Ash.Error.Forbidden{}} = create_scenario(ctx.tenant, actor)
      end
    end

    test "reads come back empty for user-facing actors", ctx do
      for actor <- [ctx.admin, ctx.super_admin, ctx.tenant],
          resource <- [Scenario, ScenarioExecution] do
        assert [] == Ash.read!(resource, actor: actor, tenant: ctx.tenant.id),
               "#{inspect(resource)} leaked to #{inspect(actor.__struct__)}"
      end
    end

    test "updates and deletes are forbidden", ctx do
      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.update(ctx.scenario, %{name: "renamed"},
                 actor: ctx.admin,
                 tenant: ctx.tenant.id
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.destroy(ctx.scenario, actor: ctx.admin, tenant: ctx.tenant.id)
    end

    test "the system actor still reads them", ctx do
      system = ReactiveProxy.SystemActor.new()
      assert [_] = Ash.read!(Scenario, actor: system, tenant: ctx.tenant.id)
      assert [_] = Ash.read!(ScenarioExecution, actor: system, tenant: ctx.tenant.id)
    end
  end

  test "with the scenarios flag on, a member creates and reads scenarios", ctx do
    set_feature_flag(:scenarios_enabled, true)

    assert {:ok, scenario} = create_scenario(ctx.tenant, ctx.admin)
    assert [%{id: id}] = Ash.read!(Scenario, actor: ctx.admin, tenant: ctx.tenant.id)
    assert id == scenario.id
  end
end
