defmodule AlterneraProxy.Proxy.Streaming.Bridge.H1ToH2ResponseCacheTest do
  @moduledoc """
  The response cache on the HTTP/1.1 door with an HTTP/2 upstream (spec 062
  S4): the bridge (`H1ToH2Translator`) keeps a copy of the upstream's body
  beside the client's stream and stores it when the exchange completes; a
  hit is answered at the door without the bridge. An upstream that resets
  the stream mid-body leaves nothing stored.
  """
  # async: false — switches the bridge on through the application env.
  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient, only: [start_raw_upstream: 1]

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.ResponseFill
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder

  @store "bridged"

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()
    Application.put_env(:alternera_proxy, :streaming_bridge_h1_to_h2, true)
    on_exit(fn -> Application.delete_env(:alternera_proxy, :streaming_bridge_h1_to_h2) end)

    # H2-only outbound makes the forwarder engage the H1→H2 translator.
    tenant =
      AlterneraProxy.TestHelpers.create_tenant(%{allowed_outbound_protocols: [:h2c, :h2]})

    on_exit(fn -> File.rm_rf(ResponseFill.cache_dir(tenant.id)) end)

    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "bridged response cache",
      host_pattern: "127.0.0.1",
      enabled: true,
      implementation: [
        %{
          "type" => "around",
          "plugin" => "response_cache",
          "settings" => %{"store" => @store, "limits" => %{"spill_threshold_bytes" => 1024}},
          "id" => "rc",
          "steps" => [%{"id" => "up", "type" => "upstream"}]
        }
      ]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    %{tenant: tenant}
  end

  defp upstream(frames) do
    parent = self()

    start_raw_upstream(fn _request ->
      send(parent, :upstream_called)
      frames
    end)
  end

  defp exchange(tenant, authority) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, inbound} = :gen_tcp.accept(listener, 2_000)
    :gen_tcp.close(listener)

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok = :gen_tcp.controlling_process(inbound, task.pid)

    :ok =
      :gen_tcp.send(
        client,
        "GET /page HTTP/1.1\r\nHost: #{authority}\r\nConnection: close\r\n\r\n"
      )

    response = drain(client)
    Task.await(task, 10_000)
    response
  end

  defp drain(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> drain(sock, acc <> bytes)
      _closed -> acc
    end
  end

  defp entries(tenant), do: Store.list_keys(tenant.id, {:named, @store}).keys

  # The entry, once the door has written it (it does so as the body ends,
  # which can trail the client's last byte on a loaded machine).
  defp stored(tenant, attempts \\ 40) do
    case entries(tenant) do
      [%{stored_key: key}] ->
        {:ok, %{value: value}} = Store.lookup(tenant.id, {:named, @store}, key)
        value

      [] when attempts > 0 ->
        Process.sleep(50)
        stored(tenant, attempts - 1)
    end
  end

  defp body, do: :binary.copy("bridged-", 4_096)

  test "a miss over the bridge is kept, trailers included; the hit answers at the door",
       %{tenant: t} do
    pieces = for <<piece::binary-size(8_192) <- body()>>, do: {:data, piece, false}

    authority =
      upstream(
        [{:headers, [{":status", "200"}, {"content-type", "text/plain"}], false}] ++
          pieces ++ [{:headers, [{"x-checksum", "abc"}], true}]
      )

    miss = exchange(t, authority)
    assert miss =~ "HTTP/1.1 200"
    # The upstream's trailers end the chunked body, not a second head.
    refute miss =~ "502"
    assert String.ends_with?(miss, "0\r\nx-checksum: abc\r\n\r\n")
    assert_received :upstream_called
    Process.sleep(100)

    value = stored(t)
    assert {:file, path, size} = value["body"]
    assert size == byte_size(body())
    assert File.read!(path) == body()
    assert value["trailers"] == [["x-checksum", "abc"]]

    hit = exchange(t, authority)
    refute_received :upstream_called
    assert hit =~ "HTTP/1.1 200"
    assert hit =~ "Age:"
    assert hit =~ ~r/transfer-encoding: chunked/i
    assert hit =~ "x-checksum: abc"
  end

  test "an upstream reset mid-body leaves nothing stored", %{tenant: t} do
    authority =
      upstream([
        {:headers, [{":status", "200"}, {"content-type", "text/plain"}], false},
        {:data, "part", false},
        {:rst_stream, 2}
      ])

    _cut = exchange(t, authority)
    Process.sleep(100)
    assert entries(t) == []

    _cut = exchange(t, authority)
    assert_received :upstream_called
    assert_received :upstream_called
  end
end
