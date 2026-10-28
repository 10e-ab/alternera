defmodule AlterneraProxy.Proxy.Streaming.ForwardedTargetRecordingTest do
  @moduledoc """
  Where a request was sent, recorded on the exchange (`forwarded_url`,
  `forwarded_host`, `Proxy.ForwardedTarget`) when a pipeline's request steps
  moved it, on the HTTP/1.1 pool path, the H1-to-H2 bridge and the HTTP/2
  holder codec. The exchange's `url` stays the client's; a pipeline that
  did not move the request records neither.

  async: false — the rows are written by the application's recorder buffer,
  which reaches the test's sandbox only in shared mode, and the bridge is
  switched on through the application env.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.Proxy.Streaming.H2HolderRegistry
  alias AlterneraProxy.TrafficRepo

  defmodule OkPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, _body, conn} = Plug.Conn.read_body(conn)

      conn
      |> Plug.Conn.put_resp_header("x-path", conn.request_path)
      |> Plug.Conn.send_resp(200, "ok")
    end
  end

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()
    :ok
  end

  defp request_pipeline(tenant, rewrites) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "move #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      conditions: [],
      request_transformations: rewrites
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp await_row(tenant_id, attempts \\ 150) do
    result =
      TrafficRepo.query(
        "SELECT url, forwarded_url, forwarded_host, upstream_protocol, original_request " <>
          "FROM http_exchanges WHERE tenant_id = $1 LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[url, forwarded_url, forwarded_host, protocol, original]]}} ->
        %{
          url: url,
          forwarded_url: forwarded_url,
          forwarded_host: forwarded_host,
          upstream_protocol: protocol,
          original_request: original
        }

      _ when attempts > 0 ->
        Process.sleep(20)
        await_row(tenant_id, attempts - 1)

      other ->
        flunk("no recorded exchange: #{inspect(other)}")
    end
  end

  # -- HTTP/1.1 ----------------------------------------------------------------

  defp start_h1_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          _ = :gen_tcp.recv(sock, 0, 2_000)

          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
          )

          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
    end)

    port
  end

  defp start_forwarder(opts) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task = Task.async(fn -> H1PoolForwarder.handle_connection(inbound, opts) end)
    {client, task}
  end

  defp h1_exchange(tenant, host_header) do
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

    :ok =
      :gen_tcp.send(
        client,
        "GET /orders?a=1 HTTP/1.1\r\nHost: #{host_header}\r\nConnection: close\r\n\r\n"
      )

    response = recv_all(client)
    Task.await(task, 5_000)
    response
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  describe "HTTP/1.1 pool" do
    test "a path rewrite records the URL it was sent to, the url stays the client's" do
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      request_pipeline(tenant, [%{"type" => "rewrite", "new_path" => "/moved"}])
      port = start_h1_upstream()

      assert h1_exchange(tenant, "127.0.0.1:#{port}") =~ "200 OK"

      row = await_row(tenant.id)
      assert row.url == "http://127.0.0.1:#{port}/orders?a=1"
      assert row.forwarded_url == "http://127.0.0.1:#{port}/moved?a=1"
      # The Host sent was the client's.
      assert row.forwarded_host == nil
    end

    test "a host rewrite records the URL and the Host it was sent with" do
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      port = start_h1_upstream()

      request_pipeline(tenant, [%{"type" => "rewrite_host", "target_host" => "127.0.0.1:#{port}"}])

      # The client names a port nothing listens on; the rewrite moves it.
      {:ok, dead} = :gen_tcp.listen(0, [:binary])
      {:ok, dead_port} = :inet.port(dead)
      :gen_tcp.close(dead)

      assert h1_exchange(tenant, "127.0.0.1:#{dead_port}") =~ "200 OK"

      row = await_row(tenant.id)
      assert row.url == "http://127.0.0.1:#{dead_port}/orders?a=1"
      assert row.forwarded_url == "http://127.0.0.1:#{port}/orders?a=1"
      assert row.forwarded_host == "127.0.0.1:#{port}"
    end

    test "a query value the tenant redacts is redacted in the url, forwarded_url and original url" do
      tenant =
        AlterneraProxy.TestHelpers.create_tenant(%{
          redaction_enabled: true,
          redact_query_params: ["a"]
        })

      request_pipeline(tenant, [
        %{"type" => "rewrite", "new_path" => "/moved"},
        %{"type" => "headers", "set" => %{"X-Added" => "1"}}
      ])

      port = start_h1_upstream()

      assert h1_exchange(tenant, "127.0.0.1:#{port}") =~ "200 OK"

      row = await_row(tenant.id)

      for url <- [row.url, row.forwarded_url, row.original_request["url"]] do
        assert is_binary(url)
        refute url =~ "a=1", "query value kept in #{url}"
      end

      assert row.forwarded_url =~ "/moved?"
    end

    test "a pipeline that changes only a header records no forwarded target" do
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      request_pipeline(tenant, [%{"type" => "headers", "set" => %{"X-Added" => "1"}}])
      port = start_h1_upstream()

      assert h1_exchange(tenant, "127.0.0.1:#{port}") =~ "200 OK"

      row = await_row(tenant.id)
      assert %{} = row.original_request
      assert row.forwarded_url == nil
      assert row.forwarded_host == nil
    end
  end

  # -- H1 → H2 bridge ------------------------------------------------------------

  describe "H1-to-H2 bridge" do
    setup do
      H2HolderRegistry
      |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
      |> Enum.each(fn pid ->
        if Process.alive?(pid) do
          try do
            GenServer.stop(pid, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      Application.put_env(:alternera_proxy, :streaming_bridge_h1_to_h2, true)
      on_exit(fn -> Application.delete_env(:alternera_proxy, :streaming_bridge_h1_to_h2) end)
      :ok
    end

    test "a path rewrite on a bridged request records the URL it was sent to" do
      # H2-only outbound: the forwarder engages the bridge instead of the pool.
      tenant =
        AlterneraProxy.TestHelpers.create_tenant(%{allowed_outbound_protocols: [:h2c, :h2]})

      request_pipeline(tenant, [%{"type" => "rewrite", "new_path" => "/moved"}])
      port = AlterneraProxy.H2TestClient.start_bandit({OkPlug, []})

      response = h1_exchange(tenant, "127.0.0.1:#{port}")
      assert response =~ "200 OK"
      assert response =~ ~r/x-path: \/moved/i

      row = await_row(tenant.id)
      assert row.upstream_protocol == "HTTP/2"
      assert row.url == "http://127.0.0.1:#{port}/orders?a=1"
      assert row.forwarded_url == "http://127.0.0.1:#{port}/moved?a=1"
      assert row.forwarded_host == nil
    end
  end

  # -- HTTP/2 holder codec ---------------------------------------------------------

  describe "HTTP/2" do
    import AlterneraProxy.H2TestClient,
      only: [connect: 2, send_request: 4, read_response: 2, get_headers: 2, start_bandit: 1]

    test "a path rewrite records the URL it was sent to, the url stays the client's" do
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      request_pipeline(tenant, [%{"type" => "rewrite", "new_path" => "/moved"}])
      authority = "127.0.0.1:#{start_bandit({OkPlug, []})}"

      conn = connect(tenant.id, auth_info: %{})
      conn = send_request(conn, 1, get_headers(authority, "/orders?a=1"), nil)
      {_conn, "200", _body, _headers} = read_response(conn, 1)

      row = await_row(tenant.id)
      assert row.url == "http://#{authority}/orders?a=1"
      assert row.forwarded_url == "http://#{authority}/moved?a=1"
      assert row.forwarded_host == nil
    end

    # On HTTP/2 the recorded `host` header is the one forwarded, so the
    # forwarded Host is compared with the client's `:authority`.
    test "a host rewrite records the URL and the Host it was sent with" do
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      upstream = "127.0.0.1:#{start_bandit({OkPlug, []})}"
      request_pipeline(tenant, [%{"type" => "rewrite_host", "target_host" => upstream}])

      {:ok, dead} = :gen_tcp.listen(0, [:binary])
      {:ok, dead_port} = :inet.port(dead)
      :gen_tcp.close(dead)
      authority = "127.0.0.1:#{dead_port}"

      conn = connect(tenant.id, auth_info: %{})
      conn = send_request(conn, 1, get_headers(authority, "/orders?a=1"), nil)
      {_conn, "200", _body, _headers} = read_response(conn, 1)

      row = await_row(tenant.id)
      assert row.url == "http://#{authority}/orders?a=1"
      assert row.forwarded_url == "http://#{upstream}/orders?a=1"
      assert row.forwarded_host == upstream
    end

    test "a pipeline that changes only a header records no forwarded target" do
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      request_pipeline(tenant, [%{"type" => "headers", "set" => %{"x-added" => "1"}}])
      authority = "127.0.0.1:#{start_bandit({OkPlug, []})}"

      conn = connect(tenant.id, auth_info: %{})
      conn = send_request(conn, 1, get_headers(authority, "/orders"), nil)
      {_conn, "200", _body, _headers} = read_response(conn, 1)

      row = await_row(tenant.id)
      assert %{} = row.original_request
      assert row.forwarded_url == nil
      assert row.forwarded_host == nil
    end
  end
end
