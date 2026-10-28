defmodule AlterneraProxy.Proxy.HttpExchangeTraceTest do
  @moduledoc """
  `http_exchanges.trace_id`: the trace an exchange belongs to when it is not
  its own id (`Proxy.TraceContext`). It is written by the recording path
  from the ctx key of the same name, and nil (left out of the insert) when
  the ctx has none: the exchange's own id is then its trace. The rows are
  written through `TrafficRepo`, so they are read back with it, not Ash.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 0]

  alias AlterneraProxy.Proxy.Streaming.Recording
  alias AlterneraProxy.TrafficRepo

  @moduletag :use_traffic_repo

  describe "recorded from the ctx" do
    defp record(tenant_id, ctx_extra) do
      Recording.start_stream(
        request_headers: [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", "api.example.test"},
          {":path", "/traced"}
        ],
        on_overflow: :truncate,
        tenant_id: tenant_id,
        url: "https://api.example.test/traced"
      )
      |> Recording.capture_response_headers([{":status", "200"}])
      |> Recording.capture_response_data("ok")
      |> Recording.emit(
        Map.merge(
          %{tenant_id: tenant_id, client_ip: "127.0.0.1", client_protocol: "HTTP/1.1"},
          ctx_extra
        )
      )
    end

    defp wait_for_trace(record_id, attempts \\ 100) do
      case TrafficRepo.query(
             "SELECT trace_id FROM http_exchanges WHERE id = $1",
             [Ecto.UUID.dump!(record_id)]
           ) do
        {:ok, %{rows: [[trace_id]]}} ->
          trace_id && Ecto.UUID.load!(trace_id)

        _ when attempts > 0 ->
          Process.sleep(20)
          wait_for_trace(record_id, attempts - 1)

        other ->
          flunk("no row for #{record_id}: #{inspect(other)}")
      end
    end

    test "the ctx's trace_id is stored on the row" do
      tenant = create_tenant()
      trace_id = Uniq.UUID.uuid7()

      assert {:ok, view} = record(tenant.id, %{trace_id: trace_id})
      assert wait_for_trace(view.id) == trace_id
    end

    test "a ctx without one stores nil" do
      tenant = create_tenant()

      assert {:ok, view} = record(tenant.id, %{})
      assert wait_for_trace(view.id) == nil
    end
  end
end
