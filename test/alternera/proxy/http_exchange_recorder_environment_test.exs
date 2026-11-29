defmodule Alternera.Proxy.HttpExchangeRecorderEnvironmentTest do
  @moduledoc """
  The environment a request ran in (`Proxy.RequestEnvironment`) is stamped
  on its `http_exchanges` row and on the live broadcast the monitor reads.
  """
  # async: false — subscribes to the global StreamBuffer, as the termination
  # test does.
  use Alternera.DataCase, async: false
  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.Proxy.HttpExchangeRecorder
  alias Alternera.Proxy.Response
  alias Alternera.StreamBuffer
  alias Alternera.StreamTypes
  alias Alternera.Testing.Environment
  alias Alternera.TrafficRepo

  @moduletag :use_traffic_repo

  setup do
    tenant = create_tenant(%{})

    Licensing.put_test_override(
      :features,
      Licensing.configured_features() |> Map.new() |> Map.put(:environments, true)
    )

    env =
      Environment
      |> Ash.Changeset.for_create(:create, %{tenant_id: tenant.id, name: "QA"})
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    stream = StreamTypes.http_exchanges(StreamTypes.normalize_tenant_id(tenant.id))
    StreamBuffer.subscribe([stream], self(), [])
    on_exit(fn -> StreamBuffer.unsubscribe(self()) end)

    %{tenant: tenant, env: env, stream: stream}
  end

  defp prepared(tenant_id, proxy_user_id) do
    %{
      record_id: Uniq.UUID.uuid7(),
      method: "GET",
      url: "https://upstream.test/env",
      headers: %{"accept" => "*/*"},
      query_params: %{},
      client_ip: "127.0.0.1",
      user_agent: "ex-unit",
      requested_at: DateTime.utc_now(),
      auth_method: :none,
      auth_ip: "127.0.0.1",
      tenant_id: tenant_id,
      proxy_user_id: proxy_user_id,
      client_protocol: "HTTP/1.1",
      inbound_connection_id: nil,
      outbound_connection_id: nil,
      raw_request_headers: nil,
      matching_pipelines: [],
      record_execution: false
    }
  end

  defp fetch_environment(record_id, attempts \\ 50) do
    case TrafficRepo.query(
           "SELECT environment_id FROM http_exchanges WHERE id = $1",
           [Ecto.UUID.dump!(record_id)]
         ) do
      {:ok, %{rows: [[nil]]}} -> {:ok, nil}
      {:ok, %{rows: [[env]]}} -> {:ok, Ecto.UUID.load!(env)}
      _ when attempts > 0 -> Process.sleep(20) && fetch_environment(record_id, attempts - 1)
      other -> {:error, other}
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

  defp response, do: %Response{status: 200, headers: %{}, body: "ok", trailers: [], private: %{}}

  test "the proxy user's environment lands on the row and the broadcast", ctx do
    user = create_proxy_user(ctx.tenant, %{environment_id: ctx.env.id})
    prepared = prepared(ctx.tenant.id, user.id)

    HttpExchangeRecorder.record_exchange_async(prepared, response(), 1_000, 0)

    env_id = ctx.env.id
    assert {:ok, ^env_id} = fetch_environment(prepared.record_id)
    assert %{environment_id: ^env_id} = await_new_exchange(ctx.stream, prepared.record_id)
  end

  test "a request in no environment stores none", ctx do
    prepared = prepared(ctx.tenant.id, nil)

    HttpExchangeRecorder.record_exchange_async(prepared, response(), 1_000, 0)

    assert {:ok, nil} = fetch_environment(prepared.record_id)
    assert %{environment_id: nil} = await_new_exchange(ctx.stream, prepared.record_id)
  end
end
