defmodule Alternera.Landscape.CallsTest do
  @moduledoc """
  The calls per system read from the recorded exchanges (plan 072 phase 1):
  counts, failures (no status or 5xx; a 4xx is an answer), the typical
  answer, the series, the flows and the clients, and a host by its
  forwarded URL.
  """

  use Alternera.DataCase, async: true

  import Alternera.ListFixtures

  alias Alternera.Landscape.Calls
  alias Alternera.Landscape.Systems
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{})
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    {:ok, tenant: tenant, admin: %{admin | current_tenant_id: tenant.id}}
  end

  defp read(ctx, bucket \\ :day) do
    {:ok, matcher} = Systems.matcher(ctx.tenant.id, ctx.admin)
    now = DateTime.utc_now()
    Calls.read(ctx.tenant.id, matcher, DateTime.add(now, -7, :day), now, bucket)
  end

  test "counts the calls to a system, its failures, its flows and clients", ctx do
    {:ok, erp} =
      Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "api.erp.example"}
      ])

    flow = Ecto.UUID.generate()

    create_http_exchange(ctx.tenant, %{
      url: "https://api.erp.example/a",
      status_code: 200,
      response_time_us: 10_000,
      applied_pipeline_ids: [flow],
      client_name: "shop"
    })

    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/b", status_code: 404})
    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/c", status_code: 503})
    create_http_exchange(ctx.tenant, %{url: "https://api.erp.example/d", status_code: nil})

    # The forwarded URL wins over the URL the client asked for.
    create_http_exchange(ctx.tenant, %{
      url: "https://front.example/e",
      forwarded_url: "https://api.erp.example/e"
    })

    create_http_exchange(ctx.tenant, %{url: "https://elsewhere.example/"})

    # A simulation's call is not the system's real traffic.
    create_http_exchange(ctx.tenant, %{
      url: "https://api.erp.example/simulated",
      simulation_run_id: Ecto.UUID.generate()
    })

    assert {:ok, calls} = read(ctx)
    summary = Calls.for_system(calls, erp.id)

    assert summary.calls == 5
    assert summary.failed == 2
    assert Calls.failure_rate(summary) == 0.4
    assert summary.typical_ms
    assert summary.last_at
    assert length(summary.series) in 7..8
    assert summary.series |> Enum.map(&elem(&1, 1)) |> Enum.sum() == 5

    assert %{pipeline_id: ^flow, calls: 1} = Enum.find(summary.flows, &(&1.pipeline_id == flow))
    assert %{calls: 4} = Enum.find(summary.flows, &is_nil(&1.pipeline_id))
    assert Enum.any?(summary.clients, &(&1.client_name == "shop" and &1.pipeline_id == flow))

    assert Calls.host_calls(calls, "elsewhere.example") == {1, 0}
    assert calls.host_flows["api.erp.example"] == [flow]
  end

  test "a call a pipeline made is told from the request that set it off", ctx do
    {:ok, erp} =
      Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "api.erp.example"}
      ])

    context = Ecto.UUID.generate()
    route = Ecto.UUID.generate()
    signer = Ecto.UUID.generate()

    # The client's request, to the pipelines' own host: a request context
    # runs first, the route's pipeline last.
    request =
      create_http_exchange(ctx.tenant, %{
        url: "https://api.front.example/parts",
        applied_pipeline_ids: [context, route],
        client_name: "shop",
        client_ref: "client:#{Ecto.UUID.generate()}"
      })

    # The route's Request step calls the system, as the stand-in client and
    # signed by a forward-side pipeline.
    create_http_exchange(ctx.tenant, %{
      url: "https://api.erp.example/parts",
      applied_pipeline_ids: [signer],
      client_name: "front pipelines",
      parent_exchange_id: request.id
    })

    assert {:ok, calls} = read(ctx)
    summary = Calls.for_system(calls, erp.id)

    assert [
             %{
               client_name: "shop",
               client_ref: "client:" <> _,
               pipeline_id: ^route,
               signer_id: ^signer,
               made_by_pipeline?: true,
               calls: 1
             }
           ] = summary.clients

    assert [%{pipeline_id: ^route, calls: 1}] = summary.flows
    assert calls.host_flows["api.erp.example"] == [route]
  end

  test "a system with no calls has an empty summary, per hour as well", ctx do
    assert {:ok, calls} = read(ctx, :hour)
    summary = Calls.for_system(calls, Ecto.UUID.generate())
    assert summary.calls == 0
    assert Calls.failure_rate(summary) == nil
    assert length(summary.series) in 168..169
  end
end
