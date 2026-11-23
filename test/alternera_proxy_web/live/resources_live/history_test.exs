defmodule AlterneraProxyWeb.ResourcesLive.HistoryTest do
  @moduledoc "A version shows a reference as the referenced record's key, as the grid does."

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Resources.Records
  alias AlterneraProxy.Resources.Registry
  alias AlterneraProxyWeb.ResourcesLive.History

  test "reference ids become lookup keys; a deleted target's id stays" do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")
    ctx = %{tenant_id: tenant.id, actor: admin}
    unit = Registry.get("finance.unit_of_measure")

    {:ok, kg} = Records.create(unit, ctx, %{code: "KG", name: "Kilogram"})
    {:ok, t} = Records.create(unit, ctx, %{code: "T", name: "Tonne"})
    {:ok, g} = Records.create(unit, ctx, %{code: "G", name: "Gram", base_unit_id: kg.id})
    {:ok, g} = Records.update(unit, ctx, g, %{base_unit_id: t.id})
    {:ok, _} = Records.update(unit, ctx, g, %{base_unit_id: nil})
    :ok = Records.delete(unit, ctx, t)

    {:ok, versions} = Records.versions(unit, ctx, g.id)
    refs = History.reference_labels(unit, ctx, versions)

    [cleared, moved, created] = History.rows(versions, refs)
    assert created.changes["base_unit_id"] == %{from: nil, to: "KG"}
    # T is deleted, so its id shows.
    assert moved.changes["base_unit_id"] == %{from: "KG", to: t.id}
    assert cleared.changes["base_unit_id"] == %{from: t.id, to: nil}

    assert [%{field: "base_unit_id", a: "KG"} | _] =
             History.compare(created.version, moved.version, refs)
             |> Enum.filter(&(&1.field == "base_unit_id"))
  end
end
