defmodule AlterneraProxy.Proxy.HttpExchangeRecorderTestMatchingTest do
  @moduledoc """
  Feature 044 Phase D: the test-decision window of a request
  (`test_matching_time_us`) and how it was answered (`test_matching_mode`)
  ride the prepared request into the `http_exchanges` row and the live
  `{:new_exchange, map}` broadcast.

  The insert path is a batched TrafficRepo `insert_all`, so every db_record
  carries both keys whether its builder set them or not, and the mode is
  normalised to text there.
  """
  # async: false — subscribes to the global StreamBuffer, on which the recorder's
  # own Task broadcasts every tenant's exchanges.
  use AlterneraProxy.DataCase, async: false
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.HttpExchangeRecorder
  alias AlterneraProxy.Proxy.Response
  alias AlterneraProxy.StreamBuffer
  alias AlterneraProxy.StreamTypes
  alias AlterneraProxy.TrafficRepo

  @moduletag :use_traffic_repo

  setup do
    tenant = create_tenant(%{})
    # The recorder broadcasts from its own Task: subscribe to the GLOBAL
    # buffer (as `http_exchange_recorder_termination_test.exs` does).
    stream = StreamTypes.http_exchanges(StreamTypes.normalize_tenant_id(tenant.id))
    StreamBuffer.subscribe([stream], self(), [])
    on_exit(fn -> StreamBuffer.unsubscribe(self()) end)

    %{tenant: tenant, stream: stream}
  end

  defp prepared(tenant_id, extra \\ %{}) do
    Map.merge(
      %{
        record_id: Uniq.UUID.uuid7(),
        method: "GET",
        url: "https://upstream.test/matched",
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
      },
      extra
    )
  end

  defp response do
    %Response{
      status: 200,
      headers: %{},
      body: "ok",
      trailers: [],
      private: %{upstream_protocol: "HTTP/1.1"}
    }
  end

  defp fetch_row(record_id, attempts \\ 50) do
    case TrafficRepo.query(
           "SELECT test_matching_time_us, test_matching_mode FROM http_exchanges WHERE id = $1",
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

  test "a host the tests do not name records its lookup time and :no_host_tests", %{
    tenant: tenant
  } do
    prepared =
      prepared(tenant.id, %{test_matching_time_us: 123, test_matching_mode: :no_host_tests})

    HttpExchangeRecorder.record_exchange_async(prepared, response(), 1_500, 0)

    assert {:ok, [123, "no_host_tests"]} = fetch_row(prepared.record_id)
  end

  test "an evaluated miss records the mode that evaluated it", %{tenant: tenant} do
    for mode <- [:compiled, :interpreted] do
      prepared = prepared(tenant.id, %{test_matching_time_us: 40, test_matching_mode: mode})

      HttpExchangeRecorder.record_exchange_async(prepared, response(), 1_500, 0)

      assert {:ok, [40, recorded]} = fetch_row(prepared.record_id)
      assert recorded == Atom.to_string(mode)
    end
  end

  test "a request that never reached test matching records nil and :skipped", %{tenant: tenant} do
    prepared = prepared(tenant.id)

    HttpExchangeRecorder.record_exchange_async(prepared, response(), 1_500, 0)

    assert {:ok, [nil, "skipped"]} = fetch_row(prepared.record_id)
  end

  test "the failure builder carries both", %{tenant: tenant} do
    prepared = prepared(tenant.id, %{test_matching_time_us: 77, test_matching_mode: :compiled})

    HttpExchangeRecorder.record_failed_exchange_async(
      prepared,
      "Failed to connect to upstream",
      2_000,
      502,
      "Failed to connect to upstream",
      "text/plain"
    )

    assert {:ok, [77, "compiled"]} = fetch_row(prepared.record_id)
  end

  test "the live broadcast map carries both", %{tenant: tenant, stream: stream} do
    prepared = prepared(tenant.id, %{test_matching_time_us: 9, test_matching_mode: :interpreted})

    HttpExchangeRecorder.record_exchange_async(prepared, response(), 1_500, 0)

    exchange = await_new_exchange(stream, prepared.record_id)

    assert exchange.test_matching_time_us == 9
    assert exchange.test_matching_mode == :interpreted
  end

  test "db records carry the fields when set and leave them out when not" do
    now = DateTime.utc_now()

    with_fields =
      HttpExchangeRecorder.attrs_to_db_record(
        %{test_matching_time_us: 5, test_matching_mode: :compiled},
        Uniq.UUID.uuid7(),
        now
      )

    without = HttpExchangeRecorder.attrs_to_db_record(%{}, Uniq.UUID.uuid7(), now)

    assert with_fields.test_matching_mode == "compiled"
    assert with_fields.test_matching_time_us == 5
    # Left out: the insert writes the columns' DEFAULT, NULL.
    refute Map.has_key?(without, :test_matching_mode)
    refute Map.has_key?(without, :test_matching_time_us)
  end
end
