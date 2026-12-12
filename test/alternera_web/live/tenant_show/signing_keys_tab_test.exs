defmodule AlterneraWeb.TenantShow.SigningKeysTabTest do
  @moduledoc """
  The Signing keys section of the Reverse Sites tab
  (`TenantShow.SigningKeysTab`): the tenant's issuer and key set
  URL, the current key or that there is none yet, and Rotate key.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Proxy.ClientIdentityToken

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    on_exit(fn -> ClientIdentityToken.forget(tenant.id) end)
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=tokens")
    view
  end

  test "it shows the issuer and the key set URL, each to copy", %{conn: conn, tenant: tenant} do
    view = open_tab(conn, tenant)

    assert has_element?(view, "#signing-keys-tab", "Signing keys")
    assert has_element?(view, "#signing-keys-tab", "Alternera-Client token")

    assert has_element?(
             view,
             "#client-identity-token-issuer-code",
             ClientIdentityToken.issuer(tenant.id)
           )

    assert has_element?(
             view,
             "#client-identity-token-key-set-url-code",
             ClientIdentityToken.key_set_url(tenant.id)
           )

    assert has_element?(view, "#client-identity-token-issuer[phx-hook='CopyContent']")
    assert has_element?(view, "#client-identity-token-key-set-url[phx-hook='CopyContent']")
  end

  test "with no key yet it says when one is made", %{conn: conn, tenant: tenant} do
    view = open_tab(conn, tenant)

    assert has_element?(
             view,
             "#client-identity-token-no-key",
             "first time a Pass client identity step signs"
           )
  end

  test "Rotate key makes a key and shows it", %{conn: conn, tenant: tenant} do
    view = open_tab(conn, tenant)

    assert has_element?(
             view,
             "#rotate-client-identity-token-key[data-confirm*='stays published for a day']"
           )

    view |> element("#rotate-client-identity-token-key") |> render_click()

    assert {:ok, %{kid: kid, algorithm: algorithm}} = ClientIdentityToken.current_key(tenant.id)
    refute has_element?(view, "#client-identity-token-no-key")
    assert has_element?(view, "#client-identity-token-current-key", kid)
    assert has_element?(view, "#client-identity-token-current-key", algorithm)
    assert_push_event(view, "notification", %{type: "success", message: "Signing key rotated"})
  end

  test "a second rotation replaces the key shown", %{conn: conn, tenant: tenant} do
    {:ok, first} = ClientIdentityToken.rotate(tenant.id)
    view = open_tab(conn, tenant)
    assert has_element?(view, "#client-identity-token-current-key", first.kid)

    view |> element("#rotate-client-identity-token-key") |> render_click()

    {:ok, second} = ClientIdentityToken.current_key(tenant.id)
    assert second.kid != first.kid
    assert has_element?(view, "#client-identity-token-current-key", second.kid)
    refute has_element?(view, "#client-identity-token-current-key", first.kid)
  end
end
