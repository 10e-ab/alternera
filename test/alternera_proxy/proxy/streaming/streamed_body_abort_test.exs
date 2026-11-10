defmodule AlterneraProxy.Proxy.Streaming.StreamedBodyAbortTest do
  @moduledoc """
  A streamed body the door drops before its filters finished aborts them
  (`Plugin.BodyFilter.abort/2`, `Pipelines.Runner.stream_abort/2`), so a
  filter frees what it holds: at the H1 door when the upstream breaks off
  mid-body, at the H2 door when the client resets the stream or closes
  the connection mid-body.

  async: false: registers a plugin under the global `:plugins` key, and
  the codecs read the tenant's settings from the global cache.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder

  # Passes the body on and tells the test process (its pid in the
  # settings) when it finishes or is aborted.
  defmodule Probe do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "door_abort_probe",
      name: "Door abort probe",
      description: "Streams the body on and reports how its stream ended.",
      directional: true,
      streams: true

    @behaviour AlterneraProxy.Plugin.BodyFilter

    @impl AlterneraProxy.Plugin
    def settings_schema, do: []
    @impl AlterneraProxy.Plugin
    def describe(_settings), do: "door abort probe"
    @impl AlterneraProxy.Plugin
    def editor, do: __MODULE__

    @impl AlterneraProxy.Plugin
    def init(%{"direction" => direction, "to" => to}),
      do: {:ok, %{direction: String.to_existing_atom(direction), to: to, seen: 0}}

    @impl AlterneraProxy.Plugin
    def signature(_settings, derived) do
      own = %{
        in: Location.own_body(Location.phase_side(derived.direction || :request)),
        path: nil
      }

      %{
        derived
        | reads: derived.reads ++ [%{location: own, at: []}],
          writes: derived.writes ++ [%{location: own, at: []}]
      }
    end

    @impl AlterneraProxy.Plugin
    def call(_inputs, opts, _context), do: {:stream, [], {__MODULE__, opts}, []}

    @impl AlterneraProxy.Plugin.BodyFilter
    def chunk(bytes, state) do
      state = %{state | seen: state.seen + 1}
      tell(state, {:chunk, state.seen})
      {:ok, bytes, state}
    end

    @impl AlterneraProxy.Plugin.BodyFilter
    def finish(state) do
      tell(state, :finished)
      {:ok, [], %{}}
    end

    @impl AlterneraProxy.Plugin.BodyFilter
    def abort(reason, state) do
      tell(state, {:aborted, reason})
      tell(state, {:aborted_seen, state.seen})
      :ok
    end

    defp tell(%{to: to}, what),
      do: send(:erlang.list_to_pid(String.to_charlist(to)), {:probe, what})
  end

  # Sends the first piece of a chunked body, then waits: the stream stays
  # open until the test ends it.
  defmodule SlowPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      conn = Plug.Conn.send_chunked(conn, 200)
      {:ok, conn} = Plug.Conn.chunk(conn, "first piece")

      receive do
        :never -> conn
      after
        3_000 -> conn
      end
    end
  end

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()

    previous = Application.get_env(:alternera_proxy, :plugins)
    Application.put_env(:alternera_proxy, :plugins, List.wrap(previous) ++ [Probe])

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :plugins, previous),
        else: Application.delete_env(:alternera_proxy, :plugins)
    end)

    tenant =
      AlterneraProxy.TestHelpers.create_tenant()
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    to = self() |> :erlang.pid_to_list() |> List.to_string()

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "probe #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      conditions: [],
      steps: [
        %{"plugin" => "door_abort_probe", "settings" => %{"direction" => "response", "to" => to}}
      ]
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)

    {:ok, tenant: tenant}
  end

  describe "the H1 door" do
    # Promises 100 bytes, sends 20, and closes.
    defp breaking_upstream do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)

      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        _ = :gen_tcp.recv(sock, 0, 2_000)

        :gen_tcp.send(
          sock,
          "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n" <>
            String.duplicate("x", 20)
        )

        :gen_tcp.close(sock)
      end)

      port
    end

    test "an upstream that breaks off mid-body aborts the filters", %{tenant: tenant} do
      upstream_port = breaking_upstream()
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, inbound} = :gen_tcp.accept(listener, 2_000)

      task =
        Task.async(fn ->
          H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
        end)

      :ok = :gen_tcp.controlling_process(inbound, task.pid)

      :ok =
        :gen_tcp.send(
          client,
          "GET /orders HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      assert_receive {:probe, {:aborted, "the body broke off: " <> _why}}, 3_000
      refute_received {:probe, :finished}
      Task.await(task, 3_000)
    end

    # A chunked body of many pieces, one every 10 ms.
    defp long_upstream do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)

      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        _ = :gen_tcp.recv(sock, 0, 2_000)
        :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
        piece = String.duplicate("x", 16_384)

        _sent =
          Enum.reduce_while(1..300, :ok, fn _i, :ok ->
            Process.sleep(10)

            case :gen_tcp.send(
                   sock,
                   Integer.to_string(byte_size(piece), 16) <> "\r\n" <> piece <> "\r\n"
                 ) do
              :ok -> {:cont, :ok}
              _closed -> {:halt, :ok}
            end
          end)

        :gen_tcp.close(sock)
      end)

      port
    end

    # The last `{:chunk, n}` the probe reported.
    defp last_chunk(last) do
      receive do
        {:probe, {:chunk, n}} -> last_chunk(n)
      after
        0 -> last
      end
    end

    test "a client gone mid-body aborts the filters with the piece they took",
         %{tenant: tenant} do
      upstream_port = long_upstream()
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      {:ok, inbound} = :gen_tcp.accept(listener, 2_000)

      task =
        Task.async(fn ->
          H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
        end)

      :ok = :gen_tcp.controlling_process(inbound, task.pid)

      :ok =
        :gen_tcp.send(
          client,
          "GET /orders HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      assert_receive {:probe, {:chunk, 2}}, 3_000
      :ok = :gen_tcp.close(client)

      assert_receive {:probe, {:aborted, "the body broke off: " <> why}}, 5_000
      assert why =~ "inbound_send_failed"
      assert_receive {:probe, {:aborted_seen, seen}}, 1_000

      # The filters that took the piece the client did not are the ones
      # aborted: they saw every piece the probe reported.
      assert seen == last_chunk(2)
      refute_received {:probe, :finished}
      Task.await(task, 5_000)
    end
  end

  describe "the H2 door" do
    setup do
      {:ok, authority: "127.0.0.1:#{start_bandit({SlowPlug, []})}"}
    end

    defp first_piece(conn) do
      case recv_content_frame(conn) do
        {{:data, 1, false, _payload, _}, conn} -> conn
        {{:headers, 1, false, _, _}, conn} -> first_piece(conn)
        {_other, conn} -> first_piece(conn)
      end
    end

    test "a client that resets the stream mid-body aborts the filters", ctx do
      conn = connect(ctx.tenant.id, auth_info: %{})
      conn = send_request(conn, 1, get_headers(ctx.authority, "/orders"))
      conn = first_piece(conn)

      # RST_STREAM(CANCEL)
      :ok = :gen_tcp.send(conn.sock, encode_frame(0x3, 0, 1, <<8::32>>))

      assert_receive {:probe, {:aborted, "the stream ended before its body did"}}, 3_000
      refute_received {:probe, :finished}
    end

    test "a connection that closes mid-body aborts the filters", ctx do
      conn = connect(ctx.tenant.id, auth_info: %{})
      conn = send_request(conn, 1, get_headers(ctx.authority, "/orders"))
      conn = first_piece(conn)
      :ok = :gen_tcp.close(conn.sock)

      assert_receive {:probe, {:aborted, reason}}, 3_000
      assert reason in ["the connection closed", "the stream ended before its body did"]
      refute_received {:probe, :finished}
    end
  end
end
