defmodule ReactiveProxyWeb.TenantShow.SslVerificationTabTest do
  @moduledoc """
  The SSL Verification tab's upstream CA upload and delete, driven by a plain
  tenant admin. Both used to fail: the resource's write policy named roles no
  membership can hold, and the tab's create call never passed the tenant the
  multitenant resource requires.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Fixtures
  alias ReactiveProxy.SSL.UpstreamCaCertificate

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    # create_user(current_tenant_id:) creates a tenant_admin membership; the
    # user is not a super admin, so the bypass plays no part.
    admin =
      create_user(%{
        email: "ssl-tab-admin-#{unique_id}@test.com",
        name: "SSL Tab Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, admin: admin, unique_id: unique_id}
  end

  defp tab_path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=ssl_verification"

  defp certificates(tenant),
    do: Ash.read!(UpstreamCaCertificate, tenant: tenant.id, authorize?: false)

  test "a tenant admin can upload and then delete an upstream CA certificate", %{
    conn: conn,
    tenant: tenant,
    admin: admin,
    unique_id: unique_id
  } do
    name = "Corp Root #{unique_id}"
    conn = log_in_user(conn, admin)
    {:ok, view, _html} = live(conn, tab_path(tenant))

    view
    |> form("form[phx-submit='upload_ca_certificate']", %{
      "ca_certificate" => %{
        "name" => name,
        "description" => "uploaded in a test",
        "cert_pem" => Fixtures.test_ca_cert_pem()
      }
    })
    |> render_submit()

    assert [%{name: ^name} = cert] = certificates(tenant)
    assert render(view) =~ name

    view
    |> element("button[phx-click='delete_ca_cert'][phx-value-id='#{cert.id}']")
    |> render_click()

    assert certificates(tenant) == []
    refute render(view) =~ name
  end
end
