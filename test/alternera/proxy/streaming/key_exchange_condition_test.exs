defmodule Alternera.Proxy.Streaming.KeyExchangeConditionTest do
  @moduledoc """
  A `key_exchange` condition through the HTTP/1.1 door, on real sockets: the
  client connection's key exchange is on the request from the first phase,
  and the upstream's on the exchange once the response head arrives. Each
  branch of an After choice sets a response header naming what it read, and
  a Rewrite writes both with `${key_exchange}` and `${upstream_key_exchange}`. The
  HTTP/2 door's request map is checked directly.
  """
  # async: false — the application's recorder writes the rows, reaching the
  # sandbox only in shared mode (`checkout_proxy_repos!/0`).
  use ExUnit.Case, async: false

  alias Alternera.Pipelines.OutboundCall
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.Proxy.Streaming.H2HolderCodec
  alias Alternera.SettingsCache

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!()
    tenant = Alternera.TestHelpers.create_tenant()

    tenant =
      tenant
      |> Ash.Changeset.for_update(:update, %{ssl_skip_verification_hostnames: ["localhost"]},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    %{server_config: server_config} =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: [{:key, {:rsa, 2048, 65_537}}],
          peer: [{:key, {:rsa, 2048, 65_537}}]
        },
        client_chain: %{
          root: [{:key, {:rsa, 2048, 65_537}}],
          peer: [{:key, {:rsa, 2048, 65_537}}]
        }
      })

    pipeline!(tenant)
    %{tenant: tenant, cert: Keyword.take(server_config, [:cert, :key, :cacerts])}
  end

  test "plain connections on both sides read as Not TLS", %{tenant: tenant} do
    port = upstream(:tcp, [])
    head = exchange(tenant, :tcp, nil, :http, port)

    assert head =~ ~r/\r\nx-client: none\r\n/i
    assert head =~ ~r/\r\nx-upstream: none\r\n/i
    assert head =~ ~r/\r\nx-template: none\/none\r\n/i
  end

  test "a post-quantum client and a classical TLS 1.3 upstream", %{tenant: tenant, cert: cert} do
    port = upstream(:tls, cert ++ [supported_groups: [:x25519, :secp256r1]])
    head = exchange(tenant, :tls, cert, :https, port)

    assert head =~ ~r/\r\nx-client: post_quantum\r\n/i
    assert head =~ ~r/\r\nx-upstream: classical\r\n/i
    assert head =~ ~r/\r\nx-template: post_quantum\/classical\r\n/i
  end

  test "a TLS 1.2 upstream, and a post-quantum one", %{tenant: tenant, cert: cert} do
    port = upstream(:tls, cert ++ [versions: [:"tlsv1.2"]])
    assert exchange(tenant, :tcp, nil, :https, port) =~ ~r/\r\nx-upstream: tls12\r\n/i

    port = upstream(:tls, cert)
    assert exchange(tenant, :tcp, nil, :https, port) =~ ~r/\r\nx-upstream: post_quantum\r\n/i
  end

  test "a pipeline's call takes its calling exchange's client key exchange",
       %{tenant: tenant, cert: cert} do
    # A Request step's call reaches the forward door on a plain loopback
    # socket (`Proxy.ForwardCall`); its client is the exchange that made it.
    port = upstream(:tls, cert)

    head =
      exchange(tenant, :tcp, nil, :https, port,
        forward_call: %{exchange_id: Uniq.UUID.uuid7(), client_key_exchange: "post_quantum"}
      )

    assert head =~ ~r/\r\nx-client: post_quantum\r\n/i

    assert %{client_key_exchange: "classical"} =
             OutboundCall.context_fields(%{
               exchange_request: %{key_exchange: "classical"}
             })

    assert %{client_key_exchange: nil} = OutboundCall.context_fields(%{})
  end

  test "the HTTP/2 door's request carries its client connection's key exchange", %{cert: cert} do
    {{:tcp, client}, plain} = connect(:tcp, nil)
    state = H2HolderCodec.test_init_state(plain, tenant_id: nil, idle_timeout_ms: 60_000)
    headers = [{":method", "GET"}, {":scheme", "http"}, {":authority", "a"}, {":path", "/"}]
    assert %{key_exchange: "none"} = H2HolderCodec.build_pipeline_request(state, headers)
    :gen_tcp.close(client)

    {{:tls, client}, tls} = connect(:tls, cert)
    state = H2HolderCodec.test_init_state(tls, tenant_id: nil, idle_timeout_ms: 60_000)
    assert %{key_exchange: "post_quantum"} = H2HolderCodec.build_pipeline_request(state, headers)
    :ssl.close(client)
  end

  # After: one choice per connection, a branch per value, each setting a
  # header to the value it matched.
  defp pipeline!(tenant) do
    choice = fn field ->
      header = "X-" <> String.capitalize(field)

      %{
        "type" => "choice",
        "id" => "ke-#{field}",
        "branches" =>
          for value <- ~w(post_quantum classical tls12 none) do
            %{
              "when" => [%{"type" => "key_exchange", "field" => field, "value" => value}],
              "steps" => [
                %{
                  "id" => "set-#{field}-#{String.replace(value, "_", "-")}",
                  "plugin" => "rewrite",
                  "settings" => %{
                    "rewrites" => [%{"type" => "headers", "set" => %{header => value}}]
                  }
                }
              ]
            }
          end,
        "otherwise" => []
      }
    end

    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "key exchange",
      host_pattern: "localhost",
      enabled: true,
      after: [choice.("client"), choice.("upstream"), template_step()]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # The same two values written by `${key_exchange}` and
  # `${upstream_key_exchange}` (`Plugin.Variables`).
  defp template_step do
    %{
      "id" => "ke-template",
      "plugin" => "rewrite",
      "settings" => %{
        "rewrites" => [
          %{
            "type" => "headers",
            "set" => %{"X-Template" => "${key_exchange}/${upstream_key_exchange}"}
          }
        ]
      }
    }
  end

  # A one-shot upstream, plain or TLS with `opts`.
  defp upstream(:tcp, _opts) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      {:ok, _request} = :gen_tcp.recv(sock, 0, 5_000)
      :ok = :gen_tcp.send(sock, response())
      :gen_tcp.close(sock)
    end)

    port
  end

  defp upstream(:tls, opts) do
    {:ok, listener} = :ssl.listen(0, opts ++ [:binary, active: false, reuseaddr: true])
    {:ok, {_, port}} = :ssl.sockname(listener)

    spawn_link(fn ->
      {:ok, transport} = :ssl.transport_accept(listener, 5_000)
      {:ok, sock} = :ssl.handshake(transport, 5_000)
      {:ok, _request} = :ssl.recv(sock, 0, 5_000)
      :ok = :ssl.send(sock, response())
      :ssl.close(sock)
    end)

    port
  end

  defp response, do: "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"

  # One request through `H1PoolForwarder`, the client connecting over
  # `client` (`:tcp`, or `:tls` with the server certificate `cert`), the
  # upstream dialed over `scheme`. Returns the response head.
  defp exchange(tenant, client, cert, scheme, upstream_port, opts \\ []) do
    {client_sock, inbound} = connect(client, cert)

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(
          inbound,
          [tenant_id: tenant.id, upstream_scheme: scheme] ++ opts
        )
      end)

    request =
      "GET /orders HTTP/1.1\r\nHost: localhost:#{upstream_port}\r\nConnection: close\r\n\r\n"

    :ok = send_to(client_sock, request)
    response = drain(client_sock)
    Task.await(task, 5_000)
    [head | _] = :binary.split(response, "\r\n\r\n")
    head <> "\r\n"
  end

  defp connect(:tcp, _cert) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, inbound} = :gen_tcp.accept(listener, 5_000)
    :gen_tcp.close(listener)
    {{:tcp, client}, inbound}
  end

  defp connect(:tls, cert) do
    {:ok, listener} = :ssl.listen(0, cert ++ [:binary, active: false, reuseaddr: true])
    {:ok, {_, port}} = :ssl.sockname(listener)
    parent = self()

    spawn_link(fn ->
      {:ok, client} =
        :ssl.connect(~c"localhost", port, [:binary, active: false, verify: :verify_none], 5_000)

      :ok = :ssl.controlling_process(client, parent)
      send(parent, {:client, client})
    end)

    {:ok, transport} = :ssl.transport_accept(listener, 5_000)
    {:ok, inbound} = :ssl.handshake(transport, 5_000)

    client =
      receive do
        {:client, client} -> client
      after
        5_000 -> raise "client connect timeout"
      end

    {{:tls, client}, inbound}
  end

  defp send_to({:tcp, sock}, data), do: :gen_tcp.send(sock, data)
  defp send_to({:tls, sock}, data), do: :ssl.send(sock, data)

  defp drain(conn, acc \\ <<>>) do
    case recv(conn) do
      {:ok, bytes} -> drain(conn, acc <> bytes)
      _ -> acc
    end
  end

  defp recv({:tcp, sock}), do: :gen_tcp.recv(sock, 0, 5_000)
  defp recv({:tls, sock}), do: :ssl.recv(sock, 0, 5_000)
end
