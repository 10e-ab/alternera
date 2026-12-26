defmodule Alternera.Alerts.LateSchedulesTest do
  @moduledoc """
  From when `Alerts.Watcher` counts a schedule as late: the times that
  passed while the tenant had Pipelines off (`Alternera.TenantFeatures`)
  were not missed.
  """
  use Alternera.DataCase, async: true

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.TestHelpers

  alias Alternera.Alerts.Watcher
  alias Alternera.Pipelines.Trigger
  alias Alternera.Repo
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures

  test "turning Pipelines on again starts the count anew" do
    tenant = create_tenant()

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "nightly",
        host_pattern: "queue.invalid",
        enabled: true,
        implementation: [%{"id" => "up", "type" => "upstream"}]
      })

    Trigger
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "daily",
        pipeline_id: pipeline.id,
        as_client_id: create_client(tenant, %{pipelines_may_act_as: true}).id,
        mode: :cron,
        cron: "0 3 * * *",
        enabled: true
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false)

    Repo.query!("UPDATE pipeline_triggers SET updated_at = now() - interval '5 days'")
    assert [%{since: since}] = Watcher.read_schedules(tenant.id)
    assert DateTime.diff(DateTime.utc_now(), since, :day) == 5

    for on? <- [false, true],
        do: {:ok, _} = TenantFeatures.put(tenant, :pipelines, on?, SystemActor.new())

    assert [%{since: since}] = Watcher.read_schedules(tenant.id)
    assert DateTime.diff(DateTime.utc_now(), since) < 60
  end
end
