defmodule AlterneraProxy.Mcp.QueryGuardsScanCapTest do
  @moduledoc """
  `apply_scan_cap/5` used to hand `ScanCap` a `nil` row budget. The budget is
  the cap query's OFFSET, and Ecto reads `offset: ^nil` as no offset rather
  than raising — so the query returned the newest row and the cutoff became
  the last millisecond of traffic. It was invisible only because the cutoff
  could not be decoded at all; the day that was fixed, every filtered MCP
  traffic window would have collapsed to "now".
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Mcp.QueryGuards

  test "a filtered window is left alone while the tenant is under its row budget" do
    tenant = create_tenant(%{name: "McpScanCap #{System.unique_integer([:positive])}"})

    for _ <- 1..3 do
      AlterneraProxy.Proxy.HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://example.com/mcp-scan-cap",
        status_code: 200,
        response_time_us: 100,
        requested_at: DateTime.utc_now(),
        responded_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    from_date = DateTime.add(DateTime.utc_now(), -24, :hour)
    to_date = DateTime.utc_now()

    # Three rows against the 1,000,000 default: nothing to cap. Passing no
    # budget would instead cut the window down to the newest of the three.
    assert {^from_date, ^to_date} =
             QueryGuards.apply_scan_cap(from_date, to_date, tenant.id, "http_exchanges", 1)
  end

  test "no filters means the cap is not consulted at all" do
    tenant = create_tenant(%{name: "McpScanCap #{System.unique_integer([:positive])}"})
    from_date = DateTime.add(DateTime.utc_now(), -24, :hour)
    to_date = DateTime.utc_now()

    assert {^from_date, ^to_date} =
             QueryGuards.apply_scan_cap(from_date, to_date, tenant.id, "http_exchanges", 0)
  end
end
