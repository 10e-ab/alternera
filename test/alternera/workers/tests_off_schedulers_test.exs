defmodule Alternera.Workers.TestsOffSchedulersTest do
  @moduledoc """
  Scheduled probes and scenarios of a tenant that turned Tests off
  (`Alternera.TenantFeatures`): none is enqueued at the tick, and a job
  already enqueued does nothing.
  """
  use Alternera.DataCase, async: false
  use Oban.Testing, repo: Alternera.ObanRepo

  # async: false: the feature flags are application environment.
  @moduletag :use_oban_repo

  import Alternera.TestHelpers

  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias Alternera.Testing.{Scenario, ScenarioExecution, Test}
  alias Alternera.Workers.{ProbeScheduler, ScenarioScheduler}

  setup do
    set_feature_flag(:probes_enabled, true)
    set_feature_flag(:scenarios_enabled, true)
    %{tenant: create_tenant()}
  end

  defp create!(resource, tenant, attrs) do
    resource
    |> Ash.Changeset.for_create(:create, Map.put(attrs, :tenant_id, tenant.id))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # A job inserted by the tick stays in the table instead of running at once.
  defp tick(schedule), do: Oban.Testing.with_testing_mode(:manual, schedule)

  defp off(tenant), do: {:ok, _} = TenantFeatures.put(tenant, :tests, false, SystemActor.new())

  test "probes", %{tenant: tenant} do
    probe =
      create!(Test, tenant, %{
        name: "Up?",
        type: :probe,
        target_url: "http://127.0.0.1:1/",
        status_code: 200,
        schedule_enabled: true,
        cron_schedule: "* * * * *"
      })

    args = %{"action" => "execute", "test_id" => probe.id, "tenant_id" => tenant.id}
    off(tenant)
    tick(&ProbeScheduler.schedule_due_tests/0)
    refute_enqueued(worker: ProbeScheduler, args: args)
    assert :ok = perform_job(ProbeScheduler, args)

    assert %{rows: [[0]]} =
             Alternera.Repo.query!("SELECT count(*) FROM test_executions WHERE tenant_id = $1", [
               Ecto.UUID.dump!(tenant.id)
             ])

    {:ok, _} = TenantFeatures.put(tenant, :tests, true, SystemActor.new())
    tick(&ProbeScheduler.schedule_due_tests/0)
    assert_enqueued(worker: ProbeScheduler, args: args)
  end

  test "scenarios", %{tenant: tenant} do
    scenario =
      create!(Scenario, tenant, %{
        name: "Nightly",
        steps: [],
        enabled: true,
        schedule_enabled: true,
        cron_schedule: "* * * * *"
      })

    args = %{"action" => "execute", "scenario_id" => scenario.id, "tenant_id" => tenant.id}
    off(tenant)
    tick(&ScenarioScheduler.schedule_due_scenarios/0)
    refute_enqueued(worker: ScenarioScheduler, args: args)
    assert :ok = perform_job(ScenarioScheduler, args)
    assert Ash.read!(ScenarioExecution, tenant: tenant.id, authorize?: false) == []

    {:ok, _} = TenantFeatures.put(tenant, :tests, true, SystemActor.new())
    tick(&ScenarioScheduler.schedule_due_scenarios/0)
    assert_enqueued(worker: ScenarioScheduler, args: args)
  end
end
