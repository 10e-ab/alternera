defmodule AlterneraWeb.TenantShow.KeyExchangeTabTest do
  @moduledoc """
  Certificates → Key exchange on the tenant page: the policy form and its
  save bar, the minimum TLS version, exceptions by host, and the hosts
  Require would have refused.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures

  alias Alternera.Accounts.Tenant
  alias Alternera.Settings

  setup %{conn: conn} do
    tenant = create_tenant()
    id = System.unique_integer([:positive])
    user = create_user(%{email: "kx-#{id}@test.com", current_tenant_id: tenant.id})
    %{conn: log_in_user(conn, user), tenant: tenant}
  end

  defp open(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=key_exchange")
    render_async(view)
    view
  end

  defp reload(tenant), do: Ash.get!(Tenant, tenant.id, authorize?: false)

  test "Require is saved through the bar, report-only by default", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)

    assert has_element?(view, "#key-exchange-upstream-prefer[checked]")
    refute has_element?(view, "#key-exchange-upstream-report-only")
    assert has_element?(view, "#key-exchange-save[disabled]")

    view
    |> form("#key-exchange-policy-form", policy: %{upstream: "require"})
    |> render_change()

    assert has_element?(view, "#key-exchange-upstream-report-only[checked]")
    assert has_element?(view, "#key-exchange-unsaved", "1 unsaved change")

    view |> element("#key-exchange-minimum-tls-tls13") |> render_click()
    assert has_element?(view, "#key-exchange-minimum-tls-tls13[aria-checked=true]")
    assert has_element?(view, "#key-exchange-unsaved", "2 unsaved changes")

    view |> form("#key-exchange-policy-form") |> render_submit()

    saved = reload(tenant)
    assert saved.key_exchange_upstream == :require
    assert saved.key_exchange_upstream_report_only == true
    assert saved.minimum_tls_version == :tls13
    assert saved.key_exchange_client == :prefer
    assert has_element?(view, "#key-exchange-unsaved", "No unsaved changes")

    # The proxy reads the saved policy from the settings cache.
    assert %{key_exchange_upstream: :require, minimum_tls_version: :tls13} =
             Settings.get_settings(tenant.id)
  end

  test "Discard puts the stored policy back", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)

    view
    |> form("#key-exchange-policy-form", policy: %{client: "require"})
    |> render_change()

    assert has_element?(view, "#key-exchange-client-require[checked]")

    view |> element("#key-exchange-discard") |> render_click()

    assert has_element?(view, "#key-exchange-client-prefer[checked]")
    assert reload(tenant).key_exchange_client == :prefer
  end

  test "leaving with unsaved changes asks first", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)

    view
    |> form("#key-exchange-policy-form", policy: %{upstream: "require"})
    |> render_change()

    render_click(view, "switch_tab", %{"tab" => "ssl_verification"})

    assert has_element?(view, "#key-exchange-leave-question", "open Verification")
  end

  test "an exception needs a reason, and is saved and removed at once", %{
    conn: conn,
    tenant: tenant
  } do
    view = open(conn, tenant)

    view
    |> form("#key-exchange-exception-form",
      exception: %{pattern: "legacy.example.com", direction: "upstream", reason: ""}
    )
    |> render_submit()

    assert has_element?(view, "#key-exchange-exception-error", "Every exception needs a reason.")
    assert reload(tenant).key_exchange_exceptions == []

    view
    |> form("#key-exchange-exception-form",
      exception: %{
        pattern: "Legacy.Example.com",
        direction: "upstream",
        setting: "classical_only",
        reason: "Fails on the larger hello"
      }
    )
    |> render_submit()

    assert [%{"pattern" => "legacy.example.com", "setting" => "classical_only"}] =
             reload(tenant).key_exchange_exceptions

    assert has_element?(view, "#key-exchange-exception-0", "legacy.example.com")
    assert has_element?(view, "#key-exchange-exception-0", "Classical only")
    refute has_element?(view, "#key-exchange-exception-error")

    view |> element("#key-exchange-exception-remove-0") |> render_click()

    assert reload(tenant).key_exchange_exceptions == []
    refute has_element?(view, "#key-exchange-exception-0")
  end

  test "add and remove start from the stored list, not the one the tab opened with", %{
    conn: conn,
    tenant: tenant
  } do
    view = open(conn, tenant)

    # Saved elsewhere (another admin, the assistant) after the tab opened.
    {:ok, _} =
      Tenant.update(
        tenant,
        %{key_exchange_exceptions: [exception("other.example.com", "client")]},
        authorize?: false
      )

    view
    |> form("#key-exchange-exception-form",
      exception: %{
        pattern: "legacy.example.com",
        direction: "upstream",
        setting: "allow_classical",
        reason: "Old appliance"
      }
    )
    |> render_submit()

    assert ["other.example.com", "legacy.example.com"] =
             Enum.map(reload(tenant).key_exchange_exceptions, & &1["pattern"])

    # A remove names the exception, so the row it was drawn at does not matter.
    {:ok, _} =
      Tenant.update(
        reload(tenant),
        %{key_exchange_exceptions: [exception("legacy.example.com", "upstream")]},
        authorize?: false
      )

    view
    |> element("#key-exchange-exception-remove-1")
    |> render_click()

    assert reload(tenant).key_exchange_exceptions == []
  end

  test "exceptions saved outside the tab are stored cleaned up", %{tenant: tenant} do
    {:ok, saved} =
      Tenant.update(
        tenant,
        %{
          key_exchange_exceptions: [
            %{
              "pattern" => " Legacy.Example.com ",
              "direction" => "upstream ",
              "setting" => "allow_classical",
              "reason" => " Old appliance "
            }
          ]
        },
        authorize?: false
      )

    assert saved.key_exchange_exceptions == [exception("legacy.example.com", "upstream")]
    assert reload(tenant).key_exchange_exceptions == saved.key_exchange_exceptions

    assert {:error, %Ash.Error.Invalid{}} =
             Tenant.update(
               tenant,
               %{
                 key_exchange_exceptions: [%{exception("a.example", "upstream") | "reason" => ""}]
               },
               authorize?: false
             )
  end

  defp exception(pattern, direction) do
    %{
      "pattern" => pattern,
      "direction" => direction,
      "setting" => "allow_classical",
      "reason" => "Old appliance"
    }
  end

  test "lists the hosts Require would refuse and fills an exception in for one", %{
    conn: conn,
    tenant: tenant
  } do
    create_outbound_connection(tenant, %{
      host: "erp.example.test",
      tls_version: "TLSv1.3",
      key_exchange: "x25519",
      key_exchange_would_refuse: true
    })

    create_outbound_connection(tenant, %{
      host: "old.example.test",
      tls_version: "TLSv1.2",
      key_exchange: "secp256r1",
      key_exchange_would_refuse: true
    })

    create_inbound_connection(tenant, %{
      target_host: "shop.example.test",
      tls_version: "TLS 1.3",
      key_exchange: "x25519",
      key_exchange_would_refuse: true
    })

    # Not marked: not on the list.
    create_outbound_connection(tenant, %{
      host: "bank.example.test",
      tls_version: "TLSv1.3",
      key_exchange: "X25519MLKEM768"
    })

    view = open(conn, tenant)

    erp = "#key-exchange-would-refuse-upstream-erp\\.example\\.test"
    old = "#key-exchange-would-refuse-upstream-old\\.example\\.test"
    shop = "#key-exchange-would-refuse-client-shop\\.example\\.test"

    assert has_element?(view, erp, "Server chose x25519")
    assert has_element?(view, old, "TLS 1.2 only")
    assert has_element?(view, shop, "Client used x25519")
    refute has_element?(view, "#key-exchange-would-refuse-upstream-bank\\.example\\.test")

    view |> element("#{shop} button", "Add exception") |> render_click()

    assert has_element?(view, "#key-exchange-exception-pattern[value='shop.example.test']")
    assert has_element?(view, "#key-exchange-exception-direction option[selected][value=client]")

    view
    |> form("#key-exchange-exception-form", exception: %{reason: "Partner app, update due"})
    |> render_submit()

    assert has_element?(view, shop, "Has an exception")
    refute has_element?(view, "#{shop} button")
    assert has_element?(view, "#{erp} button", "Add exception")
  end

  test "says so when nothing was marked", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)
    assert has_element?(view, "#key-exchange-would-refuse-empty")
  end
end
