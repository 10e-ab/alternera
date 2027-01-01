defmodule Alternera.Proxy.HttpExchangeLiveRowTest do
  @moduledoc """
  The buffer keeps an exchange's database row and a few fields beside it,
  and builds the live row the monitor shows from the two once the row is
  durable. The direct insert builds it from the recorder's attributes. Both
  must say the same, and so must the row each stores. The response headers
  are redacted once: the recorder leaves those `Streaming.Recording` marked
  as redacted alone, and no others.
  """
  # async: false — switches the recorder's buffer on, starts the named
  # flusher and subscribes to the global StreamBuffer.
  use Alternera.DataCase, async: false

  @moduletag :use_traffic_repo

  import Alternera.TestHelpers, only: [create_tenant: 1, assert_eventually: 2]

  alias Alternera.DataRedactor.Scope
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Proxy.ExchangeBuffer
  alias Alternera.Proxy.HttpExchangeRecorder
  alias Alternera.Proxy.Response
  alias Alternera.StreamBuffer
  alias Alternera.StreamTypes
  alias Alternera.TrafficRepo

  @own ~w(id requested_at responded_at created_at trace_id)a

  setup do
    enabled = Application.fetch_env(:alternera, :exchange_buffer_enabled)
    :ets.delete_all_objects(:exchange_buffer)
    tenant = create_tenant(%{})
    stream = StreamTypes.http_exchanges(StreamTypes.normalize_tenant_id(tenant.id))

    on_exit(fn ->
      case enabled do
        {:ok, value} -> Application.put_env(:alternera, :exchange_buffer_enabled, value)
        :error -> Application.delete_env(:alternera, :exchange_buffer_enabled)
      end

      :ets.delete_all_objects(:exchange_buffer)
      :ets.delete_all_objects(:exchange_buffer_tenant_rows)
    end)

    %{tenant: tenant, stream: stream}
  end

  for {name, prepared, response} <- [
        {"a plain exchange", %{}, %{}},
        {"an exchange with ids, bodies, pipelines and a termination",
         %{
           method: "POST",
           headers: %{"content-type" => "text/plain", "user-agent" => "ex-unit"},
           body: "sent",
           query_params: %{"a" => "1"},
           direction: :reverse,
           trace_id: "0197a0f2-0000-7000-8000-000000000001",
           parent_exchange_id: "0197a0f2-0000-7000-8000-000000000002",
           inbound_connection_id: "0197a0f2-0000-7000-8000-000000000003",
           matching_pipelines: [%{id: "0197a0f2-0000-7000-8000-000000000004", name: "p"}]
         },
         %{
           status: 502,
           headers: %{"content-type" => "text/plain", "set-cookie" => ["a=1", "b=2"]},
           body: String.duplicate("å", 3_000),
           private: %{termination: :upstream_aborted, termination_phase: :response_body}
         }}
      ] do
    test "#{name} is stored and shown alike through the buffer and without it", context do
      prepared = Map.merge(prepared(context.tenant.id), unquote(Macro.escape(prepared)))
      response = struct!(response(), unquote(Macro.escape(response)))
      StreamBuffer.subscribe([context.stream], self(), [])
      on_exit(fn -> StreamBuffer.unsubscribe(self()) end)

      {direct_row, direct} = record(context, prepared, response, false)
      start_supervised!({ExchangeBuffer, flush_interval: 10})
      {buffered_row, buffered} = record(context, prepared, response, true)

      assert buffered_row == direct_row
      assert map_size(buffered) > 50
      assert Map.drop(buffered, @own) == direct |> Map.take(Map.keys(buffered)) |> Map.drop(@own)
    end
  end

  test "a failed exchange, and one without a client IP, is shown alike too", context do
    StreamBuffer.subscribe([context.stream], self(), [])
    on_exit(fn -> StreamBuffer.unsubscribe(self()) end)
    prepared = %{prepared(context.tenant.id) | method: "CONNECT", client_ip: nil}

    {direct_row, direct} = record_failed(context, prepared, false)
    start_supervised!({ExchangeBuffer, flush_interval: 10})
    {buffered_row, buffered} = record_failed(context, prepared, true)

    assert buffered_row == direct_row
    assert buffered.upstream_protocol == "HTTP/1.1"
    assert buffered.client_ip == nil
    # The direct insert's map leaves out what a failed exchange does not say.
    for {key, value} <- Map.drop(buffered, @own), do: assert({key, direct[key]} == {key, value})
  end

  test "an upstream protocol that is nil in the row stays nil in the live row" do
    row = %{id: Ecto.UUID.bingenerate(), upstream_protocol: nil}
    assert %{upstream_protocol: nil} = HttpExchangeRecorder.live_exchange(row, %{})
  end

  test "response headers marked as redacted are not redacted again, others are", context do
    scope = %Scope{tenant_id: context.tenant.id, headers: ["x-secret"]}
    prepared = context.tenant.id |> prepared() |> Map.put(:redaction, scope)
    headers = %{"x-secret" => "as given"}

    marked = %{response() | headers: headers, private: %{headers_redacted: true}}
    unmarked = %{response() | headers: headers}

    assert {%{"response_headers" => ^headers}, _} = record(context, prepared, marked, false)
    assert {%{"response_headers" => stored}, _} = record(context, prepared, unmarked, false)
    refute stored == headers
  end

  test "headers a step's token is taken out of are redacted, marked or not", context do
    scope = %Scope{tenant_id: context.tenant.id, headers: ["x-secret"]}

    prepared =
      context.tenant.id
      |> prepared()
      |> Map.merge(%{redaction: scope, metadata: %{"secrets" => ["request_headers"]}})

    headers = %{
      "x-secret" => "plain",
      "x-key" => WireSecrets.stamp("KEY", WireSecrets.new_token())
    }

    marked = %{response() | headers: headers, private: %{headers_redacted: true}}

    assert {%{"response_headers" => stored}, _} = record(context, prepared, marked, false)
    refute stored["x-secret"] == "plain"
  end

  test "a caller that asks for a lazy view gets the view it would have been given", context do
    prepared = prepared(context.tenant.id)

    assert {:ok, view} = HttpExchangeRecorder.build_and_record_async(prepared, response(), 1_000)

    assert {:ok, lazy} =
             HttpExchangeRecorder.build_and_record_async(prepared, response(), 1_000, 0,
               view: :lazy
             )

    assert is_function(lazy, 0)
    assert Map.drop(lazy.(), @own) == Map.drop(view, @own)
  end

  defp record_failed(context, prepared, buffer?) do
    Application.put_env(:alternera, :exchange_buffer_enabled, buffer?)
    id = Uniq.UUID.uuid7()

    HttpExchangeRecorder.record_failed_exchange_async(
      %{prepared | record_id: id},
      "refused",
      1_000,
      502,
      "refused",
      "text/plain"
    )

    stored_and_live(context, id)
  end

  # The stored row and, when the test subscribed, the live one.
  defp record(context, prepared, response, buffer?) do
    Application.put_env(:alternera, :exchange_buffer_enabled, buffer?)
    id = Uniq.UUID.uuid7()

    {:ok, _view} =
      HttpExchangeRecorder.build_and_record_async(%{prepared | record_id: id}, response, 1_000)

    stored_and_live(context, id)
  end

  defp stored_and_live(context, id) do
    assert_eventually(fn -> assert %{} = stored(id) end, timeout: 5_000)
    live = if StreamBuffer.watched?(context.stream), do: live(context.stream, id)
    {id |> stored() |> Map.drop(Enum.map(@own, &to_string/1)), live}
  end

  defp stored(id) do
    "SELECT to_jsonb(e) FROM http_exchanges e WHERE id = $1"
    |> TrafficRepo.query!([Ecto.UUID.dump!(id)])
    |> Map.fetch!(:rows)
    |> case do
      [[row]] -> row
      [] -> nil
    end
  end

  defp live(stream, id) do
    assert_receive {:stream_batch, ^stream, batch}, 3_000

    Enum.find_value(batch.messages, fn
      {:new_exchange, %{id: ^id} = exchange} -> exchange
      _ -> nil
    end) || live(stream, id)
  end

  defp prepared(tenant_id) do
    %{
      record_id: Uniq.UUID.uuid7(),
      method: "GET",
      url: "https://upstream.test/live",
      headers: %{"accept" => "*/*"},
      query_params: %{},
      client_ip: "127.0.0.1",
      user_agent: "ex-unit",
      requested_at: DateTime.utc_now(),
      auth_method: :none,
      auth_ip: "127.0.0.1",
      tenant_id: tenant_id,
      client_id: nil,
      client_protocol: "HTTP/1.1",
      inbound_connection_id: nil,
      outbound_connection_id: nil,
      raw_request_headers: nil,
      matching_pipelines: [],
      record_execution: false
    }
  end

  defp response, do: %Response{status: 200, headers: %{}, body: "ok", trailers: [], private: %{}}
end
