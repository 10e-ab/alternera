defmodule ReactiveProxy.Proxy.Streaming.H2cUpgradeBodyInspectionTest do
  @moduledoc """
  A body-matcher mock fires for a request that arrived as an HTTP/1.1
  `Upgrade: h2c` on the forward door.

  `H1PoolForwarder` hands the upgrade to `H2cUpgrade`, which starts an
  `H2HolderCodec` with the streaming decision the forwarder computed. The
  holder only defers a stream (and so only matches on its body) when that
  decision asks for an inspection buffer. The forwarder used to ask
  `PathSelector` about `:http1_h2c_upgrade`, which is refused outright, so the
  decision was nil and a tenant whose mocks match on the request body had
  them silently skipped: the request went to the upstream instead.

  Driven through `H1PoolForwarder.handle_connection/2`, not `H2cUpgrade`
  directly, because the decision is made at the forwarder's call site.
  """

  use ReactiveProxy.DataCase, async: true

  @moduletag :use_traffic_repo

  import ReactiveProxy.H2TestClient, only: [start_bandit: 1, encode_frame: 4, read_response: 2]
  import ReactiveProxy.TestHelpers, only: [create_tenant: 0]

  alias ReactiveProxy.Proxy.Streaming.{H1PoolForwarder, H2FrameRouter, H2HpackCodecPair}
  alias ReactiveProxy.Settings.TenantFlags
  alias ReactiveProxy.SettingsCache
  alias ReactiveProxy.Testing.{Test, TestMatcher}

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  # Reports every request it serves, so "the mock answered" is asserted
  # positively: the upstream is live and reachable, and it must not be hit.
  defmodule SpyPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(Keyword.fetch!(opts, :parent), {:upstream_hit, conn.request_path, body})

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "served-by-upstream")
    end
  end

  defp create_body_mock(tenant) do
    {:ok, _mock} =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "POST /h2c-body-match",
        type: :mock,
        enabled: true,
        priority: 100,
        conditions: %{
          "1" => %{"type" => "method", "value" => "POST", "enabled" => true},
          "2" => %{
            "type" => "path",
            "pattern" => "/h2c-body-match",
            "operator" => "equals",
            "enabled" => true
          },
          "3" => %{
            "type" => "request_body",
            "operator" => "contains",
            "value" => "needle",
            "enabled" => true
          }
        },
        status_code: 200,
        response_text_body: "served-by-body-mock",
        response_headers: %{"content-type" => "text/plain"}
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)

    # What the tests UI does after a mock change: derive and publish the
    # tenant's `body_inspection_required`, which `PathSelector` reads.
    {:ok, %{body_inspection_required: true}} = TenantFlags.refresh_for_tenant(tenant.id)
  end

  # The forwarder on the server end of a loopback pair, in a task that
  # carries the test's `$callers` into the sandbox. The task is also pointed
  # at this test's own `SettingsCache` instance: that is where
  # `refresh_for_tenant/1` published `body_inspection_required`, and a
  # process that inherits nothing reads the global (empty) table.
  defp start_forwarder(tenant) do
    {client, server} = ReactiveProxy.H2TestClient.loopback_pair()
    settings_cache = SettingsCache.instance_pdict_entries()

    task =
      Task.async(fn ->
        Enum.each(settings_cache, fn {k, v} -> Process.put(k, v) end)

        receive do
          :go ->
            H1PoolForwarder.handle_connection(server,
              tenant_id: tenant.id,
              client_ip: "127.0.0.1",
              upstream_scheme: :http,
              auth_info: %{record_exchange: false}
            )
        end
      end)

    :ok = :gen_tcp.controlling_process(server, task.pid)
    send(task.pid, :go)
    on_exit(fn -> :gen_tcp.close(client) end)
    {client, task}
  end

  # Reads the 101 head and returns whatever arrived after it.
  defp recv_101(sock, acc \\ <<>>) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        assert String.starts_with?(head, "HTTP/1.1 101 "), "expected a 101, got: #{head}"
        rest

      [_] ->
        {:ok, bytes} = :gen_tcp.recv(sock, 0, 5_000)
        recv_101(sock, acc <> bytes)
    end
  end

  test "a body-matcher mock answers an h2c-upgraded POST" do
    port = start_bandit({SpyPlug, parent: self()})
    tenant = create_tenant()
    create_body_mock(tenant)

    {sock, _task} = start_forwarder(tenant)
    body = ~s({"kind":"needle"})

    :ok =
      :gen_tcp.send(
        sock,
        "POST /h2c-body-match HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{port}\r\n" <>
          "Connection: Upgrade, HTTP2-Settings\r\n" <>
          "Upgrade: h2c\r\n" <>
          "HTTP2-Settings: AAMAAABkAAQAoAAAAAIAAAAA\r\n" <>
          "Content-Type: application/json\r\n" <>
          "Content-Length: #{byte_size(body)}\r\n\r\n" <> body
      )

    after_101 = recv_101(sock)
    :ok = :gen_tcp.send(sock, @preface <> encode_frame(0x4, 0, 0, <<>>))

    {:ok, frames, router} = H2FrameRouter.feed(H2FrameRouter.new(), after_101)
    conn = %{sock: sock, router: router, pending: frames, hpack: H2HpackCodecPair.new(4096, 4096)}

    {_conn, status, resp_body, _headers} = read_response(conn, 1)

    # Stream 1 carries the body from the H1 request. The mock cannot match at
    # HEADERS time, so this only passes if the holder deferred the stream,
    # buffered its DATA and re-ran matching at END_STREAM.
    assert status == "200"
    assert resp_body == "served-by-body-mock"
    refute_receive {:upstream_hit, _, _}, 300
  end
end
