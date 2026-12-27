defmodule Alternera.Testing.FlowBatchTest do
  @moduledoc """
  `Testing.FlowBatch`: which recorded requests it picks, and how the results
  add up. How one runs is `FlowRunTest`'s.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers, only: [create_tenant: 0]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import ExUnit.CaptureLog

  alias Alternera.Proxy.HttpExchange
  alias Alternera.SystemActor
  alias Alternera.Testing.FlowBatch
  alias Alternera.UUIDv7TestHelper

  setup do
    %{tenant: create_tenant()}
  end

  # A request that came in `ago` seconds ago and was answered `state`.
  defp inbound(tenant, ago, attrs \\ %{}) do
    at = DateTime.add(DateTime.utc_now(), -ago, :second)

    base = %{
      tenant_id: tenant.id,
      direction: :reverse,
      method: "GET",
      url: "https://old.example/orders/#{ago}",
      status_code: 200,
      request_headers: %{},
      response_headers: %{"content-type" => "application/json"},
      response_content_type: "application/json",
      response_text_body: ~s({"state":"NEW"}),
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      requested_at: at,
      responded_at: at
    }

    HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs))
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp pipeline(attrs \\ %{}) do
    Map.merge(
      %{
        id: "new",
        name: "new",
        priority: 100,
        enabled: false,
        host_pattern: "new.example",
        conditions: [%{"type" => "method", "operator" => "equals", "value" => "GET"}],
        before: [],
        implementation: [
          %{
            "id" => "answer",
            "plugin" => "respond",
            "settings" => %{
              "status" => 200,
              "content_type" => "application/json",
              "body" => ~s({"state":"NEW"})
            }
          }
        ],
        after: [],
        on_error: []
      },
      attrs
    )
  end

  defp requests(like, opts \\ []) do
    {:ok, picked} =
      FlowBatch.requests(
        like,
        pipeline(),
        Keyword.merge([actor: SystemActor.new(), limit: 10], opts)
      )

    picked
  end

  defp run(ids, tenant, opts \\ []) do
    FlowBatch.run(
      ids,
      pipeline(),
      [pipeline()],
      Keyword.merge(
        [
          actor: SystemActor.new(),
          tenant: tenant.id,
          describe: & &1.url,
          summarise: fn run ->
            for d <- run.diff.differences,
                do: %{key: d.key, outcome: :different, old: d.old}
          end,
          run: [tenant: tenant]
        ],
        opts
      )
    )
  end

  describe "requests/3" do
    test "picks the newest at the same host that match, and none a pipeline sent", ctx do
      oldest = inbound(ctx.tenant, 500)
      newest = inbound(ctx.tenant, 100)
      inbound(ctx.tenant, 200, %{method: "POST"})
      inbound(ctx.tenant, 210, %{url: "https://other.example/orders/1"})
      inbound(ctx.tenant, 220, %{url: "https://old.example.org/orders/1"})
      inbound(ctx.tenant, 230, %{direction: :forward})
      inbound(ctx.tenant, 240, %{parent_exchange_id: newest.id})
      inbound(create_tenant(), 250)
      # Its backend calls may still arrive.
      inbound(ctx.tenant, 5)

      assert %{ids: ids, scanned: 3, more?: false} = requests(oldest)
      assert ids == [newest.id, oldest.id]
      assert requests(oldest, limit: 1).ids == [newest.id]
    end

    test "finds the host however its URL was written", ctx do
      plain = inbound(ctx.tenant, 300, %{url: "https://old.example/a"})
      port = inbound(ctx.tenant, 200, %{url: "https://OLD.example:443/b"})
      other = inbound(ctx.tenant, 100, %{url: "https://old.example:8443/c"})

      assert requests(plain).ids == [port.id, plain.id]
      assert requests(port).ids == [port.id, plain.id]
      assert requests(other).ids == [other.id]
    end

    test "reads on past the first page", ctx do
      wanted = inbound(ctx.tenant, 1_000)
      for n <- 1..50, do: inbound(ctx.tenant, 100 + n, %{method: "POST"})

      assert %{ids: [id], scanned: 51} = requests(wanted)
      assert id == wanted.id
    end
  end

  describe "run/4" do
    test "gives a result for each request, in order, and counts them off", ctx do
      same = inbound(ctx.tenant, 300)
      other = inbound(ctx.tenant, 200, %{response_text_body: ~s({"state":"OPEN"})})
      late = inbound(ctx.tenant, 1)
      test = self()

      results =
        run([late.id, other.id, same.id], ctx.tenant, progress: &send(test, {:done, &1}))

      assert Enum.map(results, &{&1.id, &1.outcome, &1.reason}) == [
               {late.id, :not_compared, :incomplete},
               {other.id, :different, nil},
               {same.id, :same, nil}
             ]

      assert Enum.map(results, & &1.request) == [late.url, other.url, same.url]
      for n <- 1..3, do: assert_received({:done, ^n})
    end

    test "one that is gone, or that stops, does not end the rest", ctx do
      raise_module_level(FlowBatch, :warning)
      same = inbound(ctx.tenant, 300)
      gone = Ecto.UUID.generate()

      log =
        capture_log(fn ->
          assert [%{outcome: :not_compared, reason: :not_read}, %{outcome: :same}] =
                   run([gone, same.id], ctx.tenant)

          assert [%{outcome: :not_compared, reason: :crashed}] =
                   run([same.id], ctx.tenant, summarise: fn _run -> raise "boom" end)
        end)

      assert log =~ gone
      assert log =~ "boom"
    end
  end

  describe "add_up/1" do
    defp result(id, outcome, findings),
      do: %{id: id, request: id, outcome: outcome, reason: nil, findings: findings}

    test "lists a shared difference once, the most common first, with its requests" do
      state = %{key: "state", outcome: :different, old: 1}
      price = %{key: "price", outcome: :different, old: 1}
      time = %{key: "time", outcome: :ignored, old: 1}

      summary =
        FlowBatch.add_up([
          result("a", :different, [price, state]),
          result("b", :different, [%{state | old: 2}, time]),
          result("c", :same, [time])
        ])

      assert %{total: 3, counts: %{different: 2, same: 1}, ignored: 1} = summary

      assert [
               %{key: "state", count: 2, ids: ["a", "b"], old: 1},
               %{key: "price", count: 1, ids: ["a"]}
             ] = summary.findings

      assert Enum.map(summary.requests, & &1.keys) == [["price", "state"], ["state"], []]
    end

    test "a difference ignored in one request still counts in another" do
      ignored = %{key: "body", outcome: :ignored}
      real = %{key: "body", outcome: :different}

      for {first, second} <- [{ignored, real}, {real, ignored}] do
        summary =
          FlowBatch.add_up([result("a", :same, [first]), result("b", :different, [second])])

        assert [%{key: "body", outcome: :different, count: 1}] = summary.findings
        assert summary.ignored == 1
      end
    end

    test "nothing adds up to nothing" do
      assert %{total: 0, findings: [], requests: []} = FlowBatch.add_up([])
    end
  end
end
