defmodule AlterneraProxyWeb.ProxyMonitor.Shared.ScanCapTest do
  @moduledoc """
  The scan cap tightens a filtered monitor query to the most recent
  `monitor_max_scan_rows` rows. It spent its whole life returning "no cap
  needed": its query is schemaless, so `select: e.id` handed
  `UUIDv7.to_datetime/1` the raw 16 bytes instead of a UUID string, and the
  decode failed for every row.

  The budget cases matter as much as the decode. The budget IS the query's
  offset, and `offset: ^nil` is no offset in Ecto rather than an error, so a
  caller that passes no budget would otherwise cap the window at the newest
  row — every filtered MCP traffic query did exactly that.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.ProxyMonitor.Shared.ScanCap

  describe "scan_cap_cutoff/5" do
    test "caps to the row at the budget, decoding the id the query returns" do
      tenant = tenant_with_exchanges(3)

      # Budget 1 over 3 rows: the row one past the budget exists, so its
      # timestamp becomes both the tightened floor and the reported cutoff.
      assert {%DateTime{} = tightened, %DateTime{} = capped_from, 1} =
               ScanCap.scan_cap_cutoff(nil, nil, tenant.id, 1, table: "http_exchanges")

      assert tightened == capped_from
      assert DateTime.compare(tightened, DateTime.utc_now()) in [:lt, :eq]
    end

    test "caps nothing when the tenant has fewer rows than the budget" do
      tenant = tenant_with_exchanges(1)

      assert {nil, nil, nil} =
               ScanCap.scan_cap_cutoff(nil, nil, tenant.id, 10, table: "http_exchanges")
    end

    test "keeps a from_date that is already tighter than the cutoff" do
      tenant = tenant_with_exchanges(3)
      from_date = DateTime.utc_now()

      assert {^from_date, nil, nil} =
               ScanCap.scan_cap_cutoff(from_date, nil, tenant.id, 1, table: "http_exchanges")
    end

    # `offset: ^nil` is NO offset, so without the guard these would cap the
    # window at the newest row and hide everything older.
    for budget <- [nil, 0, -1] do
      test "refuses to cap on a #{inspect(budget)} row budget" do
        tenant = tenant_with_exchanges(3)
        from_date = DateTime.add(DateTime.utc_now(), -1, :hour)

        assert {^from_date, nil, nil} =
                 ScanCap.scan_cap_cutoff(from_date, nil, tenant.id, unquote(budget),
                   table: "http_exchanges"
                 )
      end
    end

    test "refuses a table that is not on the allowlist" do
      tenant = tenant_with_exchanges(0)

      assert_raise ArgumentError, ~r/disallowed table/, fn ->
        ScanCap.scan_cap_cutoff(nil, nil, tenant.id, 1, table: "tenants")
      end
    end
  end

  defp tenant_with_exchanges(count) do
    tenant = create_tenant(%{name: "ScanCap #{System.unique_integer([:positive])}"})

    for _ <- 1..count//1 do
      AlterneraProxy.Proxy.HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://example.com/scan-cap",
        status_code: 200,
        response_time_us: 100,
        client_ip: "127.0.0.1",
        request_headers: %{"user-agent" => "test-client"},
        response_headers: %{"content-type" => "application/json"},
        requested_at: DateTime.utc_now(),
        responded_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    tenant
  end
end
