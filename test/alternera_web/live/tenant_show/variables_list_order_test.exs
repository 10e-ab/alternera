defmodule AlterneraWeb.TenantShow.VariablesListOrderTest do
  @moduledoc """
  The environment selector and both variable lists on the Variables tab
  issued no `sort`, so rows could change page between visits. Environments
  come in the tenant's order (`position`; a new one goes last), variables
  by key.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Testing.{Environment, Variable}

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "var-order-admin-#{unique_id}@test.com",
        name: "Var Order Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, admin: admin, unique_id: unique_id}
  end

  defp positions(html, needles) do
    Enum.map(needles, fn needle ->
      {pos, _} = :binary.match(html, needle)
      pos
    end)
  end

  defp create_env(tenant, name) do
    Environment
    |> Ash.Changeset.for_create(:create, %{name: name}, tenant: tenant.id)
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp create_global(tenant, key) do
    Variable
    |> Ash.Changeset.for_create(:create, %{key: key, value: "v", is_global: true},
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  test "environments are listed in their order and global variables by key", %{
    conn: conn,
    tenant: tenant,
    admin: admin,
    unique_id: unique_id
  } do
    envs = for n <- ["Zulu", "Alpha", "Mike"], do: "#{n} env #{unique_id}"
    Enum.each(envs, &create_env(tenant, &1))

    keys = for n <- ["ZULU", "ALPHA", "MIKE"], do: "#{n}_#{unique_id}"
    Enum.each(keys, &create_global(tenant, &1))

    conn = log_in_user(conn, admin)
    {:ok, _view, html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

    # Created Zulu, Alpha, Mike: that is their order, not the alphabet's.
    assert positions(html, envs) == Enum.sort(positions(html, envs))

    global_table = html |> String.split("global-variables-table") |> List.last()
    assert positions(global_table, Enum.sort(keys)) == Enum.sort(positions(global_table, keys))
  end
end
