defmodule AlterneraProxy.Pipelines.ExpectedUpdatedAtTest do
  @moduledoc """
  The `expected_updated_at` stale-write guard on `Pipeline`'s `:update`.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "p",
        host_pattern: "api.example.com"
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant, pipeline: pipeline}
  end

  defp update_pipeline(pipeline, tenant, params) do
    pipeline
    |> Ash.Changeset.for_update(:update, params, actor: SystemActor.new(), tenant: tenant.id)
    |> Ash.update()
  end

  test "an equal expected_updated_at lets the update through", %{tenant: t, pipeline: p} do
    assert {:ok, %{name: "q"}} =
             update_pipeline(p, t, %{name: "q", expected_updated_at: p.updated_at})
  end

  test "an older expected_updated_at is refused with the current one", %{tenant: t, pipeline: p} do
    {:ok, changed} = update_pipeline(p, t, %{name: "q"})
    stale = DateTime.add(changed.updated_at, -5, :second)

    assert {:error, %Ash.Error.Invalid{errors: errors}} =
             update_pipeline(changed, t, %{name: "r", expected_updated_at: stale})

    assert [%AlterneraProxy.Pipelines.Errors.StalePipeline{field: :expected_updated_at} = error] =
             errors

    assert error.updated_at == DateTime.to_iso8601(changed.updated_at)
    assert error.by == "someone"
    assert Exception.message(error) =~ "after you read it"
  end

  test "the refusal names the author of the latest version", %{tenant: t} do
    user = TestHelpers.create_user(%{current_tenant_id: t.id})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: t.id,
        name: "mine",
        host_pattern: "api.example.com"
      })
      |> Ash.create!(actor: user, tenant: t.id)

    stale = DateTime.add(pipeline.updated_at, -5, :second)

    assert {:error, %Ash.Error.Invalid{errors: [error]}} =
             update_pipeline(pipeline, t, %{name: "x", expected_updated_at: stale})

    # The name first; the email only for a user without one.
    assert error.by == if(user.name in [nil, ""], do: to_string(user.email), else: user.name)
  end

  test "without it nothing is checked", %{tenant: t, pipeline: p} do
    {:ok, changed} = update_pipeline(p, t, %{name: "q"})
    assert {:ok, %{name: "r"}} = update_pipeline(changed, t, %{name: "r"})
  end
end
