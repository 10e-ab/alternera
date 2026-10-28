defmodule AlterneraProxy.Mcp.TrafficTimelineBudgetTest do
  @moduledoc """
  `get_http_traffic_timeline` stops walking buckets once its time budget is
  spent and refuses, rather than returning a count that is short.
  """
  # async: false — sets :mcp_timeline_budget_ms in the application env, which
  # every other timeline call would read.
  use AlterneraProxyWeb.ConnCase, async: false

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Mcp.ProxyTools
  alias AlterneraProxy.TestHelpers

  test "a walk past its budget is refused, not cut short" do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :log_viewer)
    ListFixtures.create_http_exchange(tenant)

    Application.put_env(:alternera_proxy, :mcp_timeline_budget_ms, -1)
    on_exit(fn -> Application.delete_env(:alternera_proxy, :mcp_timeline_budget_ms) end)

    assert {:error, error} =
             ProxyTools
             |> Ash.ActionInput.for_action(:get_http_traffic_timeline, %{hours: 1},
               actor: actor,
               tenant: tenant.id
             )
             |> Ash.run_action()

    assert Exception.message(error) =~ "Counting took longer than"
  end
end
