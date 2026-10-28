defmodule AlterneraProxy.Editing.RecheckUpdatedAtTest do
  @moduledoc """
  `RecheckUpdatedAt` refuses a write whose record moved after the changeset
  was built, even though the changeset's own (stale) data matches the
  expected `updated_at` and so passes the validation.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.Errors.StalePipeline
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.Errors.StaleTest
  alias AlterneraProxy.Testing.Test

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

    record =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "t",
          type: :mock,
          enabled: true,
          priority: 100,
          status_code: 200,
          response_text_body: "{}",
          conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
        },
        tenant: tenant.id,
        authorize?: false
      )
      |> Ash.create!()

    {:ok, tenant: tenant, pipeline: pipeline, rec: record}
  end

  defp changeset(record, tenant, params) do
    Ash.Changeset.for_update(record, :update, params, actor: SystemActor.new(), tenant: tenant.id)
  end

  defp reload(record, tenant),
    do: Ash.get!(record.__struct__, record.id, authorize?: false, tenant: tenant.id)

  test "pipeline: a write that slipped in after the changeset was built is refused", %{
    tenant: t,
    pipeline: p
  } do
    a = changeset(p, t, %{name: "A", expected_updated_at: p.updated_at})
    {:ok, b} = p |> changeset(t, %{name: "B"}) |> Ash.update()

    assert {:error, %Ash.Error.Invalid{errors: [%StalePipeline{field: :expected_updated_at} = e]}} =
             Ash.update(a)

    assert e.updated_at == DateTime.to_iso8601(b.updated_at)
    assert reload(p, t).name == "B"
  end

  test "pipeline: a matching expected_updated_at still succeeds", %{tenant: t, pipeline: p} do
    assert {:ok, %{name: "A"}} =
             p |> changeset(t, %{name: "A", expected_updated_at: p.updated_at}) |> Ash.update()

    assert reload(p, t).name == "A"
  end

  test "test: a write that slipped in after the changeset was built is refused", %{
    tenant: t,
    rec: rec
  } do
    a = changeset(rec, t, %{name: "A", expected_updated_at: rec.updated_at})
    {:ok, b} = rec |> changeset(t, %{name: "B"}) |> Ash.update()

    assert {:error, %Ash.Error.Invalid{errors: [%StaleTest{field: :expected_updated_at} = e]}} =
             Ash.update(a)

    assert e.updated_at == DateTime.to_iso8601(b.updated_at)
    assert reload(rec, t).name == "B"
  end

  test "test: a matching expected_updated_at still succeeds", %{tenant: t, rec: rec} do
    assert {:ok, %{name: "A"}} =
             rec
             |> changeset(t, %{name: "A", expected_updated_at: rec.updated_at})
             |> Ash.update()

    assert reload(rec, t).name == "A"
  end
end
