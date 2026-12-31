defmodule AlterneraWeb.TenantShow.StorageTabFreeTierTest do
  @moduledoc """
  Without advanced_retention the cleanup worker applies the HTTP exchanges
  value, in weeks, to every table; the tab's pill and Retention column used
  to show the stored per-table values and the stored interval's unit instead.
  The value is stored in days here, and shown as the weeks it comes to.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.Tenant

  setup %{conn: conn} do
    Alternera.Licensing.put_test_override(:features, %{advanced_retention: false})

    tenant =
      create_tenant()
      |> Ash.Changeset.for_update(:update, %{
        partition_interval: :day,
        http_exchanges_retention: 21,
        pipeline_executions_retention: 9
      })
      |> Ash.update!(authorize?: false)

    user = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp render_until(view, needle, attempts \\ 40) do
    html = render(view)

    cond do
      html =~ needle ->
        html

      attempts == 0 ->
        html

      true ->
        Process.sleep(50)
        render_until(view, needle, attempts - 1)
    end
  end

  test "the pill and the Retention column show what applies", %{conn: conn, tenant: tenant} do
    assert Tenant.effective_partition_interval(tenant) == :week

    {:ok, view, _html} = live(conn, ~p"/tenants/#{tenant.id}?tenants_tab=storage")
    html = render_until(view, "Rows (est.)")

    assert html =~ "Weekly partitions"
    refute html =~ "Daily partitions"
    refute html =~ "9 days"
    refute html =~ "21 days"
    refute html =~ "21 weeks"
    assert html =~ "3 weeks"
  end
end
