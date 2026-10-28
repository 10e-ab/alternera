defmodule AlterneraProxyWeb.ProxyMonitor.SslErrorInstanceFieldTest do
  @moduledoc """
  The expanded SSL-error row shows which proxy instance recorded the error.

  Certificate errors are the one recorded resource with no reliable connection
  link to derive the instance from — the client-certificate refusal path writes
  its row before any `inbound_connections` row exists — so if the field stops
  rendering there is no other way to attribute the row in a cluster.

  The field is easy to break in two ways that a plain "does the page load" test
  would not catch: dropping `:instance_id` from the tab's explicit select list,
  or dropping the field from the expanded template.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.InstanceIdentity
  alias AlterneraProxy.Proxy.CertificateError

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "SSL Error Instance User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_error(tenant, attrs) do
    CertificateError
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          host: "bad.example.test",
          port: 443,
          error_type: :self_signed,
          error_message: "self signed certificate",
          occurred_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # Clicking to expand re-fetches the row with `Ash.get/3`, which loads every
  # attribute — so this path cannot catch a missing field in the tab's explicit
  # select list.
  defp expand_row(conn, id) do
    {:ok, view, _html} = live(conn, "/monitor?monitor_tab=ssl_errors&time_range=60")
    render_async(view, 5_000)
    assert_row_rendered(view, id)

    view
    |> element("#ssl-errors-tab [data-row-id='#{id}'] .main-row-content")
    |> render_click()

    render(view)
  end

  # Restoring an expanded row from the URL renders it straight out of the list
  # query, with no re-fetch — so this path DOES depend on the select list.
  defp expand_row_via_url(conn, id) do
    short = id |> to_string() |> String.slice(-12, 12)

    {:ok, view, _html} =
      live(conn, "/monitor?monitor_tab=ssl_errors&time_range=60&ssl_errors_expanded=#{short}")

    render_async(view, 5_000)

    assert_row_rendered(view, id)

    assert has_element?(view, "[data-row-id='#{id}'][data-expanded]"),
           "row did not come back expanded from the URL"

    render(view)
  end

  defp assert_row_rendered(view, id, tries \\ 50) do
    cond do
      render(view) =~ "data-row-id=\"#{id}\"" ->
        :ok

      tries == 0 ->
        flunk("row #{id} never appeared in the monitor")

      true ->
        Process.sleep(20)
        assert_row_rendered(view, id, tries - 1)
    end
  end

  describe "expanded SSL error row" do
    test "shows the recording instance", %{conn: conn, tenant: tenant} do
      error = create_error(tenant, %{})

      # Ash's attribute default stamps this on create.
      assert error.instance_id == InstanceIdentity.id()

      html = expand_row(conn, error.id)

      assert html =~ "Instance"

      assert html =~ InstanceIdentity.id(),
             "the instance id was not rendered — is the field still in the expanded template?"
    end

    test "shows the instance on a row restored as expanded from the URL", %{
      conn: conn,
      tenant: tenant
    } do
      error = create_error(tenant, %{})

      html = expand_row_via_url(conn, error.id)

      assert html =~ InstanceIdentity.id(),
             "the instance id was not rendered — is :instance_id still in the tab's select list?"
    end

    test "shows the instance on a row with no connection link", %{conn: conn, tenant: tenant} do
      # The secure-ingress client-cert refusal shape: recorded before any
      # inbound_connections row exists, so instance_id is its only attribution.
      error =
        create_error(tenant, %{
          error_direction: :client_handshake,
          error_type: :alert_unknown_ca,
          inbound_connection_id: nil
        })

      html = expand_row(conn, error.id)

      assert html =~ InstanceIdentity.id()
    end

    test "omits the field when the row predates instance stamping", %{
      conn: conn,
      tenant: tenant
    } do
      error = create_error(tenant, %{})

      # Backfill-era rows are nil; the field is hidden rather than rendered blank.
      {1, _} =
        AlterneraProxy.Repo.update_all(
          from(e in "certificate_errors", where: e.id == type(^error.id, :binary_id)),
          set: [instance_id: nil]
        )

      html = expand_row(conn, error.id)

      refute html =~ ~r/>\s*Instance\s*</
    end
  end
end
