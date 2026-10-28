defmodule AlterneraProxyWeb.ProxyMonitor.Shared.ScanCapRescuePolicyTest do
  @moduledoc """
  The scan cap rescues a database that cannot answer right now, and nothing
  else.

  Both halves of that need a test. The tolerated half is deliberate: the cap is
  an optimisation with a 2s timeout, so a `DBConnection.ConnectionError` must
  still degrade to the untightened range rather than break the page. The
  refused half is what a catch-all used to hide — an exception of ours came
  back as a plausible `{from_date, nil, nil}`, and with the test logger at
  `:none` the only evidence was suppressed.

  `Mcp.QueryGuards.apply_scan_cap/5` is covered here too, because it wraps
  `scan_cap_cutoff/5` in a rescue of its own. A catch-all there makes the
  policy inert for the MCP caller: the exception is simply swallowed one frame
  higher, with the same plausible tuple and the same silence.

  This file is `async: false` because it swaps the `:search_repo` application
  env for a stub.
  """

  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Mcp.QueryGuards
  alias AlterneraProxyWeb.ProxyMonitor.Shared.ScanCap

  # A repo that cannot answer right now — the condition the rescue exists for.
  defmodule UnavailableRepo do
    def one(_query, _opts), do: raise(DBConnection.ConnectionError, "simulated timeout")
  end

  # A repo that raises the way our own bugs do.
  defmodule BuggyRepo do
    def one(_query, _opts), do: raise(ArgumentError, "simulated defect")
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :search_repo)
    on_exit(fn -> Application.put_env(:alternera_proxy, :search_repo, previous) end)
    :ok
  end

  defp use_repo(module), do: Application.put_env(:alternera_proxy, :search_repo, module)

  describe "a database that cannot answer is tolerated" do
    test "ScanCap degrades to the untightened range" do
      use_repo(UnavailableRepo)
      from = ~U[2020-01-01 00:00:00Z]

      assert {^from, nil, nil} =
               ScanCap.scan_cap_cutoff(from, nil, Ecto.UUID.generate(), 1,
                 table: "http_exchanges"
               )
    end

    test "QueryGuards degrades to the untightened range" do
      use_repo(UnavailableRepo)
      from = ~U[2020-01-01 00:00:00Z]
      to = ~U[2030-01-01 00:00:00Z]

      assert {^from, ^to} =
               QueryGuards.apply_scan_cap(from, to, Ecto.UUID.generate(), "http_exchanges", 1)
    end
  end

  describe "our own bugs are not" do
    test "ScanCap lets the exception propagate" do
      use_repo(BuggyRepo)

      assert_raise ArgumentError, ~r/simulated defect/, fn ->
        ScanCap.scan_cap_cutoff(nil, nil, Ecto.UUID.generate(), 1, table: "http_exchanges")
      end
    end

    test "QueryGuards lets the exception propagate" do
      use_repo(BuggyRepo)

      assert_raise ArgumentError, ~r/simulated defect/, fn ->
        QueryGuards.apply_scan_cap(nil, nil, Ecto.UUID.generate(), "http_exchanges", 1)
      end
    end
  end
end
