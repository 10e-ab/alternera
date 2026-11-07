defmodule AlterneraProxyWeb.TenantShow.CallerAssertionKeysTabTest do
  @moduledoc """
  The Caller assertion keys section of the Reverse Sites tab
  (`TenantShow.CallerAssertionKeysTab`): the tenant's issuer and key set
  URL, the current key or that there is none yet, and Rotate key. None of
  it needs the `client_auth` licence.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.CallerAssertion

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    set_client_auth(true)
    on_exit(fn -> CallerAssertion.forget(tenant.id) end)
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp set_client_auth(enabled?) do
    features = Map.new(Licensing.configured_features())

    Licensing.put_test_override(
      :features,
      features |> Map.put(:client_auth, enabled?) |> Map.put(:reverse_proxy, true)
    )
  end

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=caller_sign_in")
    view
  end

  test "it shows the issuer and the key set URL, each to copy", %{conn: conn, tenant: tenant} do
    view = open_tab(conn, tenant)

    assert has_element?(view, "#caller-assertion-keys-tab", "Caller assertion keys")
    assert has_element?(view, "#caller-assertion-keys-tab", "Alternera-Caller token")

    assert has_element?(
             view,
             "#caller-assertion-issuer-code",
             CallerAssertion.issuer(tenant.id)
           )

    assert has_element?(
             view,
             "#caller-assertion-key-set-url-code",
             CallerAssertion.key_set_url(tenant.id)
           )

    assert has_element?(view, "#caller-assertion-issuer[phx-hook='CopyContent']")
    assert has_element?(view, "#caller-assertion-key-set-url[phx-hook='CopyContent']")
  end

  test "with no key yet it says when one is made", %{conn: conn, tenant: tenant} do
    view = open_tab(conn, tenant)

    assert has_element?(
             view,
             "#caller-assertion-no-key",
             "first time an Assert caller step signs"
           )
  end

  test "Rotate key makes a key and shows it", %{conn: conn, tenant: tenant} do
    view = open_tab(conn, tenant)

    assert has_element?(
             view,
             "#rotate-caller-assertion-key[data-confirm*='stays published for a day']"
           )

    view |> element("#rotate-caller-assertion-key") |> render_click()

    assert {:ok, %{kid: kid, algorithm: algorithm}} = CallerAssertion.current_key(tenant.id)
    refute has_element?(view, "#caller-assertion-no-key")
    assert has_element?(view, "#caller-assertion-current-key", kid)
    assert has_element?(view, "#caller-assertion-current-key", algorithm)
    assert_push_event(view, "notification", %{type: "success", message: "Signing key rotated"})
  end

  test "a second rotation replaces the key shown", %{conn: conn, tenant: tenant} do
    {:ok, first} = CallerAssertion.rotate(tenant.id)
    view = open_tab(conn, tenant)
    assert has_element?(view, "#caller-assertion-current-key", first.kid)

    view |> element("#rotate-caller-assertion-key") |> render_click()

    {:ok, second} = CallerAssertion.current_key(tenant.id)
    assert second.kid != first.kid
    assert has_element?(view, "#caller-assertion-current-key", second.kid)
    refute has_element?(view, "#caller-assertion-current-key", first.kid)
  end

  test "without the licence the section shows and Rotate key works", %{
    conn: conn,
    tenant: tenant
  } do
    set_client_auth(false)
    view = open_tab(conn, tenant)

    assert has_element?(view, "#caller-assertion-keys-tab")
    view |> element("#rotate-caller-assertion-key") |> render_click()

    assert {:ok, %{kid: kid}} = CallerAssertion.current_key(tenant.id)
    assert has_element?(view, "#caller-assertion-current-key", kid)
  end
end
