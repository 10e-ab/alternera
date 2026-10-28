defmodule AlterneraProxy.Proxy.Streaming.Bridge.H1ToH2HeldBodyPacingTest do
  @moduledoc """
  A request body a pipeline holds and rewrites, sent over the H1→H2 bridge
  (`H1PoolForwarder` → `H1ToH2Translator` → `H2ConnectionHolder` → an h2c
  Bandit upstream) at the pace the upstream's flow-control window takes it.
  Fed to the translator all at once, a body larger than the holder's
  per-stream send queue overflowed it, the stream was reset and the client
  got a 502 (divergence D-13, spec 047). The queue cap is lowered for the
  test (`:h2_max_pending_send_per_stream`, read by the holder and the
  translator).

  async: false — the queue cap, the bridge switch and the body storage
  directory are global app config, and the forwarder reads the tenant's
  settings from the global cache.
  """

  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import AlterneraProxy.BodySpoolHelpers
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.Streaming.{H1PoolForwarder, H2HolderRegistry}

  @queue_cap 131_072

  # Reports the body it got to the test and answers with its size.
  defmodule UpstreamPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 20_000_000)
      send(Keyword.fetch!(opts, :parent), {:upstream_body, body})
      Plug.Conn.send_resp(conn, 200, "got:#{byte_size(body)}")
    end
  end

  setup do
    # Holders started before the cap was lowered keep the old one.
    stop_holders()

    prev_cap = Application.get_env(:alternera_proxy, :h2_max_pending_send_per_stream)
    Application.put_env(:alternera_proxy, :h2_max_pending_send_per_stream, @queue_cap)
    Application.put_env(:alternera_proxy, :streaming_bridge_h1_to_h2, true)

    on_exit(fn ->
      stop_holders()
      Application.delete_env(:alternera_proxy, :streaming_bridge_h1_to_h2)

      if prev_cap,
        do: Application.put_env(:alternera_proxy, :h2_max_pending_send_per_stream, prev_cap),
        else: Application.delete_env(:alternera_proxy, :h2_max_pending_send_per_stream)
    end)

    test_pid = self()
    handler = {__MODULE__, System.unique_integer()}

    :telemetry.attach(
      handler,
      [:alternera_proxy, :streaming, :send_queue, :overflow],
      fn _event, measurements, _metadata, _ -> send(test_pid, {:overflow, measurements}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    # H2-only outbound: the forwarder takes the bridge, not the H1 pool.
    tenant = AlterneraProxy.TestHelpers.create_tenant(%{allowed_outbound_protocols: [:h2c, :h2]})
    port = AlterneraProxy.H2TestClient.start_bandit({UpstreamPlug, parent: self()})
    Map.merge(spool_storage(), %{tenant: tenant, authority: "127.0.0.1:#{port}"})
  end

  test "a held body in memory larger than the send queue reaches the upstream whole", ctx do
    tenant = holding_pipeline(ctx.tenant, spool_threshold_bytes: 1_048_576)
    body = :binary.copy("x", 900_000)

    response = post(tenant, ctx.authority, body)

    assert response =~ ~r/\AHTTP\/1\.1 200/
    assert response =~ "got:900001"
    assert_receive {:upstream_body, received}, 5_000
    assert received == body <> "!"
    refute_received {:overflow, _}
  end

  test "a spooled body larger than the send queue reaches the upstream whole", ctx do
    tenant = holding_pipeline(ctx.tenant, spool_threshold_bytes: 65_536)
    body = :binary.copy("x", 900_000)

    response = post(tenant, ctx.authority, body)

    assert response =~ ~r/\AHTTP\/1\.1 200/
    assert response =~ "got:900001"
    assert_receive {:spilled, _}
    assert_receive {:upstream_body, received}, 5_000
    assert received == body <> "!"
    refute_received {:overflow, _}
    assert_no_held_files(ctx.scratch)
  end

  defp stop_holders do
    H2HolderRegistry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.each(fn pid ->
      try do
        GenServer.stop(pid, :normal, 1_000)
      catch
        :exit, _ -> :ok
      end
    end)
  end

  # Unlimited (`body_max_bytes: 0`), as in the system test that found D-13;
  # the no-op regex keeps the body held (an append alone would stream).
  defp holding_pipeline(tenant, settings) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "hold #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [%{"type" => "path", "pattern" => "/orders", "operator" => "equals"}],
      body_max_bytes: 0,
      request_transformations: [
        %{"type" => "body", "action" => "append", "value" => "!"},
        %{"type" => "body", "action" => "regex_replace", "pattern" => "(?!)", "replacement" => ""}
      ]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    tenant =
      tenant
      |> Ash.Changeset.for_update(
        :update,
        Map.new([{:body_transformations_enabled, true} | settings]),
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  defp post(tenant, authority, body) do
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

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok =
      :gen_tcp.send(
        client,
        "POST /orders HTTP/1.1\r\nHost: #{authority}\r\nContent-Type: text/plain\r\n" <>
          "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
      )

    response = recv_all(client)
    Task.await(task, 10_000)
    response
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end
end
