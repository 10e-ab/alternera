defmodule Alternera.Mcp.SearchRowsTest do
  @moduledoc "What `search_http_proxy_logs` answers a search with: short rows, whether more match, and what a simulation sent."
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers, only: [create_tenant: 0, member_with_key: 2]

  alias Alternera.Mcp.ProxyTools
  alias Alternera.Proxy.HttpExchange

  setup do
    tenant = create_tenant()
    run_id = Ecto.UUID.generate()
    for n <- 1..3, do: exchange(tenant, "https://shop.example.com/#{n}?token=hush", nil)
    exchange(tenant, "https://shop.example.com/simulated", run_id)
    %{tenant: tenant, run_id: run_id}
  end

  defp exchange(tenant, url, run_id) do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: url,
      request_headers: %{"accept" => "text/plain"},
      status_code: 200,
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now(),
      simulation_run_id: run_id
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp search(tenant, args) do
    {:ok, result} =
      ProxyTools
      |> Ash.ActionInput.for_action(:search_http_proxy_logs, Map.put(args, :hours, 1),
        actor: member_with_key(tenant, :log_viewer),
        tenant: tenant.id
      )
      |> Ash.run_action()

    result
  end

  test "a row is short unless its detail is asked for, or it is asked for by id", ctx do
    %{logs: [row | _]} = search(ctx.tenant, %{simulation: "without"})
    refute Map.has_key?(row, :headers)
    refute row.url =~ "hush"

    assert %{logs: [%{headers: %{"accept" => _}} | _]} = search(ctx.tenant, %{detail: true})
    assert %{logs: [%{headers: %{"accept" => _}}]} = search(ctx.tenant, %{request_id: row.id})
  end

  test "refuses a simulation filter it does not know, rather than answer all traffic", ctx do
    for tool <- [:search_http_proxy_logs, :get_http_traffic_timeline],
        value <- ["exclude", "3f1c"] do
      assert {:error, error} =
               ProxyTools
               |> Ash.ActionInput.for_action(tool, %{hours: 1, simulation: value},
                 actor: member_with_key(ctx.tenant, :log_viewer),
                 tenant: ctx.tenant.id
               )
               |> Ash.run_action()

      assert Exception.message(error) =~ "give only, without, or the id of a run"
    end
  end

  test "says that more match than it answers", ctx do
    assert %{count: 2, more: true} = search(ctx.tenant, %{limit: 2})
    all = search(ctx.tenant, %{limit: 4})
    assert all.count == 4
    refute Map.has_key?(all, :more)
  end

  test "what a simulation sent is marked, and found or left out", ctx do
    run_id = ctx.run_id

    for value <- ["only", run_id] do
      assert %{logs: [%{simulated: true, simulation_run_id: ^run_id}]} =
               search(ctx.tenant, %{simulation: value})
    end

    assert %{logs: rows} = search(ctx.tenant, %{simulation: "without"})
    assert length(rows) == 3
    refute Enum.any?(rows, &Map.has_key?(&1, :simulated))
  end
end
