defmodule ReactiveProxy.Proxy.HttpExchangeRecorderTerminationTest do
  @moduledoc """
  Feature 038 plumbing through `HttpExchangeRecorder`: the five termination
  fields ride `Response.private` (streaming path) into the `http_exchanges`
  row, the in-memory exchange view handed to synchronous callers, and the
  `{:new_exchange, map}` StreamBuffer broadcast the live monitor reads.

  The insert path is a batched TrafficRepo `insert_all`, so every db_record
  must be key-homogeneous and the atoms must be normalised to text HERE — a
  builder that forgets a key breaks every batch it shares.
  """
  use ReactiveProxy.DataCase, async: false
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.HttpExchangeRecorder
  alias ReactiveProxy.Proxy.Response
  alias ReactiveProxy.StreamBuffer
  alias ReactiveProxy.StreamTypes
  alias ReactiveProxy.TrafficRepo

  @moduletag :use_traffic_repo

  setup do
    tenant = create_tenant(%{})
    # The recorder broadcasts from its own Task, so a pdict-scoped test
    # instance never sees it: subscribe to the GLOBAL buffer (same as
    # `http_exchange_recorder_failed_insert_test.exs`).
    stream = StreamTypes.http_exchanges(StreamTypes.normalize_tenant_id(tenant.id))
    StreamBuffer.subscribe([stream], self(), [])
    on_exit(fn -> StreamBuffer.unsubscribe(self()) end)

    %{tenant: tenant, stream: stream}
  end

  defp prepared(tenant_id) do
    %{
      record_id: Uniq.UUID.uuid7(),
      method: "GET",
      url: "https://upstream.test/big",
      headers: %{"accept" => "*/*"},
      query_params: %{},
      client_ip: "127.0.0.1",
      user_agent: "ex-unit",
      requested_at: DateTime.utc_now(),
      auth_method: :none,
      auth_ip: "127.0.0.1",
      tenant_id: tenant_id,
      proxy_user_id: nil,
      client_protocol: "HTTP/1.1",
      inbound_connection_id: nil,
      outbound_connection_id: nil,
      raw_request_headers: nil,
      matching_pipelines: [],
      record_execution: false
    }
  end

  @private %{
    upstream_protocol: "HTTP/1.1",
    termination: :client_aborted,
    termination_phase: :response_body,
    termination_reason: :inbound_send_failed,
    response_delivered_bytes: 4096,
    response_advertised_bytes: 7_900_000
  }

  defp fetch_row(record_id, attempts \\ 50) do
    case TrafficRepo.query(
           "SELECT status_code, termination, termination_phase, termination_reason, " <>
             "response_delivered_bytes, response_advertised_bytes " <>
             "FROM http_exchanges WHERE id = $1",
           [Ecto.UUID.dump!(record_id)]
         ) do
      {:ok, %{rows: [row]}} ->
        {:ok, row}

      _ when attempts > 0 ->
        Process.sleep(20)
        fetch_row(record_id, attempts - 1)

      other ->
        {:error, other}
    end
  end

  defp await_new_exchange(stream, record_id) do
    assert_receive {:stream_batch, ^stream, batch}, 3_000

    case Enum.find_value(batch.messages, fn
           {:new_exchange, %{id: ^record_id} = ex} -> ex
           _ -> nil
         end) do
      nil -> await_new_exchange(stream, record_id)
      exchange -> exchange
    end
  end

  test "Response.private termination keys land as text columns", %{tenant: tenant} do
    prepared = prepared(tenant.id)

    response = %Response{
      status: 200,
      headers: %{"content-type" => "application/octet-stream"},
      body: <<>>,
      trailers: [],
      private: @private
    }

    HttpExchangeRecorder.record_exchange_async(prepared, response, 1_500, 0)

    assert {:ok, [200, "client_aborted", "response_body", "inbound_send_failed", 4096, 7_900_000]} =
             fetch_row(prepared.record_id)
  end

  test "a nil status is stored as NULL, never 0", %{tenant: tenant} do
    prepared = prepared(tenant.id)

    response = %Response{
      status: nil,
      headers: %{},
      body: <<>>,
      trailers: [],
      private: %{
        upstream_protocol: "HTTP/1.1",
        termination: :client_aborted,
        termination_phase: :request_body,
        termination_reason: :inbound_recv_failed
      }
    }

    HttpExchangeRecorder.record_exchange_async(prepared, response, 1_500, 0)

    assert {:ok, [nil, "client_aborted", "request_body", "inbound_recv_failed", nil, nil]} =
             fetch_row(prepared.record_id)
  end

  test "a response without the keys records NULLs (legacy builders stay key-homogeneous)", %{
    tenant: tenant
  } do
    prepared = prepared(tenant.id)

    response = %Response{
      status: 200,
      headers: %{},
      body: "ok",
      trailers: [],
      private: %{upstream_protocol: "HTTP/1.1"}
    }

    HttpExchangeRecorder.record_exchange_async(prepared, response, 1_500, 0)

    assert {:ok, [200, nil, nil, nil, nil, nil]} = fetch_row(prepared.record_id)
  end

  test "the live broadcast map carries all five keys", %{tenant: tenant, stream: stream} do
    prepared = prepared(tenant.id)

    response = %Response{
      status: 200,
      headers: %{},
      body: <<>>,
      trailers: [],
      private: @private
    }

    HttpExchangeRecorder.record_exchange_async(prepared, response, 1_500, 0)

    exchange = await_new_exchange(stream, prepared.record_id)

    assert exchange.termination == :client_aborted
    assert exchange.termination_phase == :response_body
    assert exchange.termination_reason == :inbound_send_failed
    assert exchange.response_delivered_bytes == 4096
    assert exchange.response_advertised_bytes == 7_900_000
  end

  test "the failure builder carries a termination given via opts", %{tenant: tenant} do
    prepared = prepared(tenant.id)

    HttpExchangeRecorder.record_failed_exchange_async(
      prepared,
      "Failed to connect to upstream",
      2_000,
      502,
      "Failed to connect to upstream",
      "text/plain",
      termination: {:upstream_aborted, :upstream_unreachable},
      termination_phase: :awaiting_response_head
    )

    assert {:ok,
            [502, "upstream_aborted", "awaiting_response_head", "upstream_unreachable", nil, nil]} =
             fetch_row(prepared.record_id)
  end
end
