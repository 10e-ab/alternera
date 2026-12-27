defmodule Alternera.Proxy.ExchangeFlowTest do
  @moduledoc """
  `Proxy.ExchangeFlow`: one inbound request and its backend calls, by
  correlation id or by trace, in the order of their migration numbers.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers, only: [create_tenant: 0]

  alias Alternera.Proxy.ExchangeFlow
  alias Alternera.Proxy.HttpExchange
  alias Alternera.UUIDv7TestHelper

  @value "order-4711"

  # Seeds a row; `:seq` is its migration number, `:ago` how many seconds ago
  # it arrived (and so its place in time). The id has a random tail, so that two
  # rows of one millisecond do not collide.
  defp seed(tenant, name, attrs) do
    {seq, attrs} = Map.pop(attrs, :seq)
    {ago, attrs} = Map.pop(attrs, :ago, 100)
    at = DateTime.add(DateTime.utc_now(), -ago, :second)

    base = %{
      id: UUIDv7TestHelper.uuid7_from_datetime(at),
      tenant_id: tenant.id,
      method: "GET",
      url: "https://example.com/#{name}",
      status_code: 200,
      request_headers: if(seq, do: %{"alternera-migration-seq" => seq}, else: %{}),
      response_headers: %{},
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      requested_at: at,
      responded_at: at
    }

    HttpExchange
    |> Ash.Changeset.for_create(:create, Map.drop(Map.merge(base, attrs), [:id]))
    |> Ash.Changeset.force_change_attribute(:id, Map.get(attrs, :id, base.id))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp inbound(tenant, attrs \\ %{}) do
    seed(
      tenant,
      "in",
      Map.merge(%{direction: :reverse, correlation_id: @value, ago: 120}, attrs)
    )
  end

  defp call(tenant, name, attrs \\ %{}),
    do: seed(tenant, name, Map.merge(%{correlation_id: @value}, attrs))

  defp names(rows), do: Enum.map(rows, &(&1.url |> URI.parse() |> Map.fetch!(:path)))

  setup do
    {:ok, tenant: create_tenant()}
  end

  describe "what belongs to the flow" do
    test "the calls that share the correlation id, by time when they have no number", ctx do
      inbound = inbound(ctx.tenant)
      call(ctx.tenant, "second", %{ago: 90})
      call(ctx.tenant, "first", %{ago: 100})
      call(ctx.tenant, "other", %{correlation_id: "order-4712"})
      call(create_tenant(), "other-tenant")

      assert {:ok, flow} = ExchangeFlow.fetch(inbound)
      assert flow.linked_by == :correlation
      assert names(flow.calls) == ["/first", "/second"]
      assert flow.nested == []
      assert flow.inbound.id == inbound.id
      refute flow.ambiguous?
      assert flow.complete?
    end

    test "the trace's when the inbound request has no correlation id", ctx do
      inbound = inbound(ctx.tenant, %{correlation_id: nil})
      call(ctx.tenant, "traced", %{correlation_id: nil, trace_id: inbound.id})

      assert {:ok, %{linked_by: :trace, calls: calls}} = ExchangeFlow.fetch(inbound)
      assert names(calls) == ["/traced"]
    end

    test "the trace's when no call shares the correlation id", ctx do
      inbound = inbound(ctx.tenant)
      call(ctx.tenant, "traced", %{correlation_id: nil, trace_id: inbound.id})

      assert {:ok, %{linked_by: :trace, calls: calls}} = ExchangeFlow.fetch(inbound)
      assert names(calls) == ["/traced"]
    end

    test "a pipeline's own calls beside those that share the id", ctx do
      inbound = inbound(ctx.tenant)
      call(ctx.tenant, "with-id", %{ago: 100, parent_exchange_id: inbound.id})
      call(ctx.tenant, "without", %{ago: 90, correlation_id: nil, parent_exchange_id: inbound.id})

      assert {:ok, %{linked_by: :correlation, calls: calls}} = ExchangeFlow.fetch(inbound)
      assert names(calls) == ["/with-id", "/without"]
    end
  end

  describe "numbers" do
    test "order the calls, whatever order they arrived in, unnumbered ones last", ctx do
      inbound = inbound(ctx.tenant)
      call(ctx.tenant, "none", %{ago: 110})
      call(ctx.tenant, "ten", %{seq: "10", ago: 100})
      call(ctx.tenant, "two", %{seq: "2", ago: 90})

      assert {:ok, flow} = ExchangeFlow.fetch(inbound)
      assert names(flow.calls) == ["/two", "/ten", "/none"]
    end

    test "keep a nested API's calls, and the call's own arrival there, apart", ctx do
      inbound = inbound(ctx.tenant)
      call(ctx.tenant, "one", %{seq: "1", ago: 110})
      call(ctx.tenant, "api", %{seq: "2", ago: 100})
      arrival = call(ctx.tenant, "api-arrival", %{seq: "2", ago: 99, direction: :reverse})
      call(ctx.tenant, "nested", %{seq: "2.1", ago: 98})

      assert {:ok, flow} = ExchangeFlow.fetch(inbound)
      assert names(flow.calls) == ["/one", "/api"]
      assert names(flow.nested) == ["/api-arrival", "/nested"]
      refute flow.ambiguous?

      # The nested API's own flow is what is numbered under its call.
      assert {:ok, nested} = ExchangeFlow.fetch(arrival)
      assert names(nested.calls) == ["/nested"]
      refute nested.ambiguous?
    end

    test "let an arrival stand in for a call that was not recorded on its way out", ctx do
      inbound = inbound(ctx.tenant)
      call(ctx.tenant, "api-arrival", %{seq: "1", direction: :reverse})

      assert {:ok, flow} = ExchangeFlow.fetch(inbound)
      assert names(flow.calls) == ["/api-arrival"]
      refute flow.ambiguous?
    end

    test "are read only when they are numbers and dots" do
      seq = &ExchangeFlow.sequence(%{request_headers: %{"Alternera-Migration-Seq" => &1}})

      assert seq.("2.10") == [2, 10]
      for value <- ["", "a", "1.", ".1", "1,2", "-1"], do: assert(seq.(value) == nil)
      assert ExchangeFlow.sequence(%{request_headers: nil}) == nil
    end
  end

  describe "the caller's side" do
    test "the caller's own request, recorded before the arrival, is no call", ctx do
      call(ctx.tenant, "callers", %{ago: 121})
      inbound = inbound(ctx.tenant)
      call(ctx.tenant, "backend")

      assert {:ok, flow} = ExchangeFlow.fetch(inbound)
      assert names(flow.calls) == ["/backend"]
    end

    test "a numbered call's own pipeline calls are in its flow without a number", ctx do
      inbound = inbound(ctx.tenant, %{seq: "2"})
      call(ctx.tenant, "numbered", %{seq: "2.1", ago: 100})
      call(ctx.tenant, "made", %{ago: 90, correlation_id: nil, parent_exchange_id: inbound.id})
      call(ctx.tenant, "elsewhere", %{ago: 80})

      assert {:ok, flow} = ExchangeFlow.fetch(inbound)
      assert names(flow.calls) == ["/numbered", "/made"]
    end
  end

  describe "what cannot be compared" do
    test "two inbound requests that share the value", ctx do
      inbound = inbound(ctx.tenant)
      other = inbound(ctx.tenant, %{ago: 110})
      call(ctx.tenant, "whose")

      for exchange <- [inbound, other] do
        assert {:ok, flow} = ExchangeFlow.fetch(exchange)
        assert flow.ambiguous?
        assert Enum.map(flow.inbounds, & &1.id) == [inbound.id, other.id]
      end
    end

    test "a flow that moved within the quiet time, until it has passed", ctx do
      inbound = inbound(ctx.tenant)
      late = call(ctx.tenant, "late", %{ago: 5})

      assert {:ok, %{complete?: false, calls: [_late]}} = ExchangeFlow.fetch(inbound)

      now = DateTime.add(late.responded_at, ExchangeFlow.quiet_seconds(), :second)
      assert {:ok, %{complete?: true}} = ExchangeFlow.fetch(inbound, now: now)

      assert {:ok, %{complete?: false}} =
               ExchangeFlow.fetch(inbound, now: now, quiet_seconds: 120)
    end

    test "a flow over the read's limit", ctx do
      inbound = inbound(ctx.tenant)
      for n <- 1..3, do: call(ctx.tenant, "c#{n}")

      assert {:ok, %{more?: true, complete?: false}} = ExchangeFlow.fetch(inbound, limit: 2)
    end
  end
end
