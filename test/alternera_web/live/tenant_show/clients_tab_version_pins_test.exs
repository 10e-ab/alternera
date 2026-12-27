defmodule AlterneraWeb.TenantShow.ClientsTabVersionPinsTest do
  @moduledoc """
  The client tab's Mock and Spy version selects (Overrides): each pins and
  clears its own type only.

  A client pins no pipeline version (its environment decides which
  pipelines it runs), so the tab offers no Pipeline select even when the
  tenant has compiled pipeline versions.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers, only: [open_client: 3, save_client: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.Client
  alias Alternera.Licensing
  alias Alternera.Pipelines.Storage, as: PipelinesStorage
  alias Alternera.Testing.TestsStorage

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    Licensing.put_test_override(:features, %{compiled_clients: true})

    {:ok, _} = PipelinesStorage.record_successful_compilation(tenant.id, 1, 1)
    {:ok, _} = PipelinesStorage.record_successful_compilation(tenant.id, 2, 1)

    for type <- [:mock, :spy], version <- 1..2 do
      {:ok, _} =
        TestsStorage.record_successful_compilation_by_type(tenant.id, type, version, "h", 1)
    end

    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp reload(user, tenant),
    do: Ash.get!(Client, user.id, tenant: tenant.id, authorize?: false)

  test "a select per type, with the tenant's versions", %{conn: conn, tenant: tenant} do
    view = open_client(conn, tenant, create_client(tenant))

    for type <- ~w(mock spy) do
      select = "form#p0-client-overrides-form select#p0-client-pin-#{type}"
      assert has_element?(view, "#{select} option[value='']", "Tenant default")
      assert has_element?(view, "#{select} option[value='0']", "Interpreted")
      assert has_element?(view, "#{select} option[value='2']", "v2")
    end

    # Compiled pipeline versions exist, but there is no pipeline pin.
    refute has_element?(view, "#p0-client-pin-pipeline")
  end

  for {type, attr} <- [
        {"mock", :mock_version},
        {"spy", :spy_version}
      ] do
    test "pins and clears the #{type} version", %{conn: conn, tenant: tenant} do
      name = unquote(type) <> "_version"
      attr = unquote(attr)
      user = create_client(tenant)
      other = create_client(tenant)
      view = open_client(conn, tenant, user)

      save_client(view, %{name => "2"})
      assert Map.fetch!(reload(user, tenant), attr) == 2
      assert has_element?(view, "#p0-client-pin-#{unquote(type)} option[value='2'][selected]")

      save_client(view, %{name => "0"})
      assert Map.fetch!(reload(user, tenant), attr) == 0

      save_client(view, %{name => ""})
      assert Map.fetch!(reload(user, tenant), attr) == nil

      # Only the named type on the named client was ever written.
      reloaded = reload(user, tenant)

      for other_attr <- [:mock_version, :spy_version] -- [attr] do
        assert Map.fetch!(reloaded, other_attr) == nil
      end

      untouched = reload(other, tenant)
      assert {untouched.mock_version, untouched.spy_version} == {nil, nil}
    end
  end
end
