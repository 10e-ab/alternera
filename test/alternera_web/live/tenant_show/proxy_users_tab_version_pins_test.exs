defmodule AlterneraWeb.TenantShow.ProxyUsersTabVersionPinsTest do
  @moduledoc """
  The per-row Mock / Spy version selectors were bare `<select
  phx-change>` elements outside any form. LiveView's client refuses a form
  event from an input that has no form ("form events require the input to be
  inside a form") and reads `phx-value-*` off the form, so a change threw in
  the browser and never reached the server. Each selector is now its own form
  carrying `user-id` and `type` as hidden inputs.

  Driving the form with `form/3 |> render_change/1` sends what the browser
  serialises, so these tests fail on a selector that is not inside a form.

  A proxy user pins no pipeline version (its environment decides which
  pipelines it runs), so the row offers no Pipeline selector even when the
  tenant has compiled pipeline versions.

  Rows arrive from an async Task, so row assertions poll.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.ProxyUser
  alias Alternera.Licensing
  alias Alternera.Pipelines.Storage, as: PipelinesStorage
  alias Alternera.Testing.TestsStorage

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    Licensing.put_test_override(:features, %{compiled_proxy_users: true})

    {:ok, _} = PipelinesStorage.record_successful_compilation(tenant.id, 1, 1)
    {:ok, _} = PipelinesStorage.record_successful_compilation(tenant.id, 2, 1)

    for type <- [:mock, :spy], version <- 1..2 do
      {:ok, _} =
        TestsStorage.record_successful_compilation_by_type(tenant.id, type, version, "h", 1)
    end

    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp tab_path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=proxy"

  defp reload(user, tenant),
    do: Ash.get!(ProxyUser, user.id, tenant: tenant.id, authorize?: false)

  defp await_row(view, user) do
    assert_eventually(fn -> assert has_element?(view, "#edit-proxy-user-#{user.id}") end)
  end

  defp form_id(type, user), do: "#proxy-user-version-#{type}-#{user.id}"

  defp choose(view, type, user, version) do
    view |> form(form_id(type, user), %{"version" => version}) |> render_change()
  end

  test "every selector is a form that names its user and type", %{conn: conn, tenant: tenant} do
    user = create_proxy_user(tenant)

    {:ok, view, _html} = live(conn, tab_path(tenant))
    await_row(view, user)

    for type <- ~w(mock spy) do
      form = form_id(type, user)
      assert has_element?(view, "form#{form}[phx-change='update_user_version']")
      assert has_element?(view, "#{form} input[name='user-id'][value='#{user.id}']")
      assert has_element?(view, "#{form} input[name='type'][value='#{type}']")
      assert has_element?(view, "#{form} select[name='version'] option[value='']")
      assert has_element?(view, "#{form} select[name='version'] option[value='0']")
      assert has_element?(view, "#{form} select[name='version'] option[value='2']", "v2")
    end

    # Compiled pipeline versions exist, but there is no pipeline pin.
    refute has_element?(view, form_id("pipeline", user))

    # No selector is left outside a form.
    refute has_element?(view, "select[phx-change='update_user_version']")
  end

  for {type, attr} <- [
        {"mock", :mock_version},
        {"spy", :spy_version}
      ] do
    test "pins and clears the #{type} version through the form", %{conn: conn, tenant: tenant} do
      type = unquote(type)
      attr = unquote(attr)
      user = create_proxy_user(tenant)
      other = create_proxy_user(tenant)

      {:ok, view, _html} = live(conn, tab_path(tenant))
      await_row(view, user)
      await_row(view, other)

      choose(view, type, user, "2")
      assert Map.fetch!(reload(user, tenant), attr) == 2

      assert_eventually(fn ->
        assert has_element?(view, "#{form_id(type, user)} option[value='2'][selected]")
      end)

      choose(view, type, user, "0")
      assert Map.fetch!(reload(user, tenant), attr) == 0

      choose(view, type, user, "")
      assert Map.fetch!(reload(user, tenant), attr) == nil

      # Only the named type on the named row was ever written.
      reloaded = reload(user, tenant)

      for other_attr <- [:mock_version, :spy_version] -- [attr] do
        assert Map.fetch!(reloaded, other_attr) == nil
      end

      untouched = reload(other, tenant)

      assert {untouched.mock_version, untouched.spy_version} == {nil, nil}
    end
  end
end
