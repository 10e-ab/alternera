defmodule Alternera.Plugins.RaiseAlert.NameUsesTest do
  @moduledoc """
  The pipelines a system's Rename dialog lists: Raise an alert steps that
  name its key or leave it out by name, as saved and as released.
  """

  use Alternera.DataCase, async: true

  import Ecto.Query
  import Alternera.TestHelpers

  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Revisions
  alias Alternera.Plugins.RaiseAlert.NameUses
  alias Alternera.Repo

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, admin: admin}
  end

  defp create(tenant, name, steps) do
    pipeline =
      %{tenant_id: tenant.id, name: name}
      |> PipelineFactory.pipeline_attrs()
      |> then(
        &Ash.Changeset.for_create(Pipeline, :create, &1, authorize?: false, tenant: tenant.id)
      )
      |> Ash.create!(tenant: tenant.id)

    set_before(pipeline, steps, [])
    pipeline
  end

  defp set_before(pipeline, steps, more) do
    from(p in "pipelines", where: p.id == type(^pipeline.id, Ecto.UUID))
    |> update([p], set: [before: fragment("?::text::jsonb", ^Jason.encode!(steps))])
    |> Repo.update_all([])

    if more != [] do
      from(p in "pipelines", where: p.id == type(^pipeline.id, Ecto.UUID))
      |> update([p], set: ^more)
      |> Repo.update_all([])
    end
  end

  defp alert(settings),
    do: %{"id" => "alert", "plugin" => "raise_alert", "settings" => settings}

  test "names the pipelines by key and by name, as saved", ctx do
    create(ctx.tenant, "about-it", [alert(%{"title" => "T", "also_about" => "billing, erp"})])
    create(ctx.tenant, "leaves-key", [alert(%{"title" => "T", "leave_out" => "erp"})])
    create(ctx.tenant, "leaves-name", [alert(%{"title" => "T", "leave_out" => "ERP"})])
    create(ctx.tenant, "other", [alert(%{"title" => "T", "also_about" => "billing"})])

    assert {:ok, %{key: ["about-it", "leaves-key"], name: ["leaves-name"]}} =
             NameUses.pipelines(ctx.tenant.id, ctx.admin, "erp", "ERP")
  end

  test "names a pipeline whose released revision still has the step", ctx do
    pipeline = create(ctx.tenant, "released", [alert(%{"title" => "T", "also_about" => "erp"})])

    # The create's version predates the steps written to the row: drop it,
    # so the pin copies the row as it stands into the revision's version.
    from(v in "pipelines_versions", where: v.version_source_id == type(^pipeline.id, Ecto.UUID))
    |> Repo.delete_all()

    :ok = Revisions.pin(ctx.tenant.id, %{pipeline.id => pipeline.revision})

    # The saved draft dropped the step; the release still runs it.
    set_before(pipeline, [],
      revision: pipeline.revision + 1,
      released_revision: pipeline.revision
    )

    assert {:ok, %{key: ["released"], name: []}} =
             NameUses.pipelines(ctx.tenant.id, ctx.admin, "erp", "ERP")
  end
end
