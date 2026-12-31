defmodule AlterneraWeb.ProxyMonitor.Shared.ScanCapTest do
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

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias AlterneraWeb.ProxyMonitor.Shared.ScanCap

  describe "what the notice says was searched" do
    @now ~U[2026-12-31 12:03:43Z]

    test "ends at the window's end, or now" do
      assert ScanCap.searched_to(nil, @now) == @now
      assert ScanCap.searched_to(~U[2027-01-01 00:00:00Z], @now) == @now
      assert ScanCap.searched_to(~U[2026-12-30 00:00:00Z], @now) == ~U[2026-12-30 00:00:00Z]
    end

    test "to the second, naming the day unless it is today" do
      searched = &ScanCap.format_searched(&1, &2, &3, @now)

      assert searched.(~U[2026-12-31 12:03:10Z], @now, "UTC") == "12:03:10 to 12:03:43"

      assert searched.(~U[2026-12-31 12:03:10Z], @now, "Europe/Stockholm") ==
               "13:03:10 to 13:03:43"

      assert searched.(~U[2026-12-30 23:59:58Z], @now, "UTC") ==
               "30 Dec 23:59:58 to 31 Dec 12:03:43"

      assert searched.(~U[2026-12-05 08:00:00Z], ~U[2026-12-05 09:30:00Z], nil) ==
               "5 Dec 08:00:00 to 09:30:00"
    end

    test "a time zone that is not known reads as UTC, and says so" do
      assert ScanCap.format_searched(~U[2026-12-31 12:03:10Z], @now, "Mars/Olympus", @now) ==
               "12:03:10 to 12:03:43 UTC"
    end
  end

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
      Alternera.Proxy.HttpExchange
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
