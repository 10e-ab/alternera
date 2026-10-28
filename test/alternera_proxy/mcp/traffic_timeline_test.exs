defmodule AlterneraProxy.Mcp.TrafficTimelineTest do
  @moduledoc """
  `get_http_traffic_timeline`: the Search page's timeline over MCP. It counts
  every exchange that matches the search filters in the range, where
  `search_http_proxy_logs` stops at its limit, so "how many calls to X" has
  an exact answer.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Mcp.ProxyTools
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :log_viewer)
    {:ok, tenant: tenant, actor: actor}
  end

  defp run(args, ctx) do
    ProxyTools
    |> Ash.ActionInput.for_action(:get_http_traffic_timeline, args,
      actor: ctx.actor,
      tenant: ctx.tenant.id
    )
    |> Ash.run_action()
  end

  test "counts the matches in total and per bucket, past the search's limit", ctx do
    for _ <- 1..3,
        do: ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://tidewave.ai/a"})

    for _ <- 1..2,
        do: ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://other.test/"})

    assert {:ok, result} = run(%{hours: 1, url_contains: "tidewave.ai"}, ctx)

    assert result.total == 3
    assert result.resolution == "minutes"
    assert result.bucket_seconds == 60
    assert [%{count: 3, start: %DateTime{}}] = result.buckets
    assert DateTime.compare(result.from, result.to) == :lt

    # The search with a limit of 1 sees one row; the timeline still counts all.
    assert {:ok, %{count: 1}} =
             ProxyTools
             |> Ash.ActionInput.for_action(
               :search_http_proxy_logs,
               %{hours: 1, url_contains: "tidewave.ai", limit: 1},
               actor: ctx.actor,
               tenant: ctx.tenant.id
             )
             |> Ash.run_action()

    assert {:ok, %{total: 5}} = run(%{hours: 1}, ctx)
  end

  test "a resolution may be given; empty buckets are left out", ctx do
    ListFixtures.create_http_exchange(ctx.tenant)

    assert {:ok, %{resolution: "seconds", bucket_seconds: 10, buckets: [%{count: 1}], total: 1}} =
             run(%{hours: 1, resolution: "seconds"}, ctx)
  end

  test "an unknown resolution and a missing range are refused", ctx do
    assert {:error, error} = run(%{hours: 1, resolution: "weeks"}, ctx)
    assert Exception.message(error) =~ "resolution must be one of"

    assert {:error, error} = run(%{url_contains: "x"}, ctx)
    assert Exception.message(error) =~ "date"
  end

  test "too many buckets are refused before anything is counted", ctx do
    # A day at one-second buckets is 86,401 COUNT queries.
    assert {:error, error} = run(%{hours: 24, resolution: "one_second"}, ctx)
    assert Exception.message(error) =~ "more than the 500"

    # The default resolution for a long range stays under the cap.
    assert {:ok, %{resolution: "days"}} = run(%{hours: 24 * 400}, ctx)
  end

  test "another tenant's traffic is not counted", ctx do
    other = TestHelpers.create_tenant()
    ListFixtures.create_http_exchange(other, %{url: "https://tidewave.ai/a"})

    assert {:ok, %{total: 0, buckets: []}} = run(%{hours: 1}, ctx)
  end
end
