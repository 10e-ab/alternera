defmodule Alternera.Alerts.PreviewTest do
  @moduledoc """
  What a watched rule would have raised in the last 30 days, from the
  counted history of every node (`alert_call_minutes`): two nodes' rows of
  one minute are summed, their answer times of different lengths merged,
  and a stretch of failing minutes raises once.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Alerts.{Preview, Settings}
  alias Alternera.Landscape.Systems
  alias Alternera.Repo
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    %{tenant: tenant, admin: admin, erp: erp}
  end

  defp row(ctx, minute, node, calls, s5xx, latency) do
    %{
      id: Ecto.UUID.dump!(Ash.UUIDv7.generate()),
      tenant_id: Ecto.UUID.dump!(ctx.tenant.id),
      system_id: Ecto.UUID.dump!(ctx.erp.id),
      rule_id: nil,
      minute: minute |> DateTime.truncate(:second) |> DateTime.to_naive(),
      node: node,
      calls: calls,
      no_answer: 0,
      s4xx: 0,
      s5xx: s5xx,
      hits: 0,
      latency: latency
    }
  end

  test "failing minutes on two nodes raise once, with every node's calls", ctx do
    now = DateTime.utc_now()

    start =
      now |> DateTime.add(-2 * 86_400, :second) |> Map.merge(%{second: 0, microsecond: {0, 0}})

    rows =
      for m <- 0..5, node <- ["a@host", "b@host"] do
        latency = if node == "a@host", do: [0, 3], else: [0, 0, 0, 0, 0, 0, 0, 2]
        row(ctx, DateTime.add(start, m * 60, :second), node, 4, 3, latency)
      end

    {12, _} = Repo.insert_all("alert_call_minutes", rows)

    {:ok, rules} = Settings.rules(ctx.tenant.id, ctx.admin)
    failing = Enum.find(rules, &(&1.id == "failing"))

    assert %{total: 1, days: days, times: [{_at, "ERP", text}]} =
             Preview.watched(ctx.tenant.id, failing, failing.numbers, [], [ctx.erp], now)

    assert length(days) == 30
    assert Enum.sum(days) == 1
    assert text =~ "of"

    slow = Enum.find(rules, &(&1.id == "slow"))

    numbers =
      Map.merge(slow.numbers, %{"against" => "fixed", "fixed_ms" => 5, "measure" => "p95"})

    assert %{total: 1} = Preview.watched(ctx.tenant.id, slow, numbers, [], [ctx.erp], now)
  end
end
