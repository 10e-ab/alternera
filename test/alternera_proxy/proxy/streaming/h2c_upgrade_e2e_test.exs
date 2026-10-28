defmodule AlterneraProxy.Proxy.Streaming.H2cUpgradeE2ETest do
  @moduledoc """
  End-to-end test for `H2cUpgrade.execute_upgrade/5` (T060).

  Drives the full upgrade dance against a loopback inbound socket pair +
  a real Bandit H2 upstream. Validates:
    1. 101 Switching Protocols response written
    2. Client preface read + validated
    3. Stream 1 dispatched to H2HolderCodec, forwarded to upstream
    4. Response flows back as H2 frames
  """

  # async: false — `setup` stops every holder in the global `H2HolderRegistry`,
  # which would kill the holders of H2 tests running at the same time.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.Streaming.{
    H2cUpgrade,
    H2FrameRouter,
    H2HolderRegistry,
    H2HpackCodecPair
  }

  # Generous: this waits on a full proxied round trip and a loaded runner is
  # slow, not broken. Split into slices so a dead upgrade process is noticed
  # long before the whole budget is spent.
  @frame_recv_timeout_ms 30_000
  @recv_slice_ms 250

  setup do
    # The request path reads settings/pipelines and the dial gets recorded; own
    # both sandbox connections so neither depends on another test's owner.
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()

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

    :ok
  end

  defmodule HelloPlug do
    @behaviour Plug
    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.put_resp_header("x-path", conn.request_path)
      |> Plug.Conn.send_resp(200, "upgraded-h2c-ok")
    end
  end

  defp start_bandit do
    {:ok, pid} =
      Bandit.start_link(
        plug: HelloPlug,
        scheme: :http,
        port: 0,
        ip: {127, 0, 0, 1},
        thousand_island_options: [num_acceptors: 1]
      )

    listener_pid =
      Supervisor.which_children(pid)
      |> Enum.find_value(fn
        {:listener, p, _, _} -> p
        _ -> nil
      end) || raise "listener not found"

    {{_, port}, _} = {ThousandIsland.Listener.listener_info(listener_pid), nil}
    {pid, port}
  end

  defp loopback_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    # Liveness bounds, not correctness ones: a loopback accept is instant when
    # the machine is idle and can be much slower when it is not, so these are
    # sized to outlast a loaded runner rather than to assert promptness.
    spawn(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 10_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    server =
      receive do
        {^ref, s} -> s
      after
        10_000 -> raise "loopback accept timeout"
      end

    {client, server}
  end

  defp encode_frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  # `upgrade` is the process running `execute_upgrade/6`, carried so a recv that
  # runs out of budget can say what that process was DOING instead of only that
  # nothing arrived. nil where no upgrade is involved.
  defp peer_state(upgrade \\ nil),
    do: %{router: H2FrameRouter.new(), pending: [], upgrade: upgrade}

  defp recv_one_frame(_sock, %{pending: [frame | rest]} = ps) do
    {frame, %{ps | pending: rest}}
  end

  defp recv_one_frame(sock, %{pending: []} = ps) do
    # Generous: this waits on a full proxied round trip, and the assertions
    # here are about protocol correctness, not latency. A tight budget just
    # turns a loaded CI runner into a spurious "frame recv failed: timeout".
    case recv_while_upgrade_lives(sock, ps.upgrade, @frame_recv_timeout_ms) do
      {:ok, bytes} ->
        case H2FrameRouter.feed(ps.router, bytes) do
          {:ok, frames, router} ->
            case frames do
              [f | rest] -> {f, %{ps | router: router, pending: rest}}
              [] -> recv_one_frame(sock, %{ps | router: router})
            end

          err ->
            raise "frame parse failed: #{inspect(err)}"
        end

      err ->
        raise "frame recv failed: #{inspect(err)}"
    end
  end

  # The upgrade runs in a linked process and this test traps exits, so a crash
  # there is delivered as a message rather than taking the test down — and the
  # test would then sit in recv for the full timeout and report the crash as
  # "frame recv failed: timeout", throwing away the reason. That is what a
  # previous round of raising this timeout was chasing. Poll in slices and
  # surface how the upgrade gave up, so a real failure names itself and fails
  # fast.
  defp recv_while_upgrade_lives(_sock, upgrade, remaining_ms) when remaining_ms <= 0 do
    {:error, {:timeout, still_running_at(upgrade)}}
  end

  defp recv_while_upgrade_lives(sock, upgrade, remaining_ms) do
    slice = min(remaining_ms, @recv_slice_ms)

    case :gen_tcp.recv(sock, 0, slice) do
      {:error, :timeout} ->
        # Only look at the mailbox once a slice has produced nothing. Checking
        # it first races the happy path: the upgrade can finish while its last
        # frames are still sitting in the socket buffer, and we would report a
        # finished upgrade as a failure with the answer already in hand.
        check_upgrade_still_serving!()
        recv_while_upgrade_lives(sock, upgrade, remaining_ms - slice)

      other ->
        other
    end
  end

  # The third way to stop answering, after crashing and returning: still
  # running, blocked on something. Neither the exit clause nor the return
  # clause fires, so without this the budget expires on a bare `:timeout` that
  # says nothing about WHERE — the whole point of the sliced recv. A stack
  # frame names the wait (an upstream dial, a pool checkout, a codec recv),
  # which is what tells a stuck upgrade apart from a merely slow one.
  defp still_running_at(nil), do: "no upgrade process tracked"

  defp still_running_at(pid) do
    case Process.info(pid, [:status, :message_queue_len, :current_stacktrace]) do
      nil ->
        "upgrade process #{inspect(pid)} is gone, and left no exit or result message"

      info ->
        "upgrade process #{inspect(pid)} still running: " <>
          "status=#{inspect(info[:status])} mailbox=#{info[:message_queue_len]} " <>
          "stack=#{inspect(info[:current_stacktrace], limit: :infinity, printable_limit: :infinity)}"
    end
  end

  # A crash is not the only way to stop answering. `execute_upgrade/6` also
  # RETURNS — cleanly, with an error tuple — and then the process exits
  # `:normal`, which the exit clause below deliberately ignores. That left the
  # early-return case burning the whole budget and reporting the blind
  # "frame recv failed: timeout" the sliced recv was introduced to eliminate.
  # Both ways of giving up now name themselves.
  defp check_upgrade_still_serving! do
    receive do
      {:EXIT, pid, reason} when reason != :normal ->
        raise "the upgrade process #{inspect(pid)} died before answering: #{inspect(reason)}"

      {:upgrade_done, result} ->
        raise "the upgrade returned #{inspect(result)} without serving the stream, " <>
                "so no frame was ever coming"
    after
      0 -> :ok
    end
  end

  # Read the next *content* frame, skipping connection-management control frames
  # (SETTINGS / WINDOW_UPDATE / PING) the codec may interleave at any time — e.g.
  # a MAX_CONCURRENT_STREAMS re-advertisement when the shared StreamBudget is
  # churned by other H2 tests under full-suite load. Keeps the strict
  # `{{:headers, ...}, ps} = ...` match from flaking on a stray SETTINGS.
  defp recv_content_frame(sock, ps) do
    case recv_one_frame(sock, ps) do
      {{:settings, _ack, _}, ps} -> recv_content_frame(sock, ps)
      {{:window_update, _sid, _}, ps} -> recv_content_frame(sock, ps)
      {{:ping, _ack, _}, ps} -> recv_content_frame(sock, ps)
      other -> other
    end
  end

  # Reads up to the proxy's SETTINGS ACK and KEEPS everything read on the way
  # there, in order. Stream 1 is dispatched from `prefix_bytes` before the
  # client's SETTINGS has even been sent, so its response frequently beats the
  # ACK onto the wire — the upstream round trip only has to finish first, which
  # it always does when the dial fails fast and often does when it succeeds.
  # Discarding those frames made the caller wait out its whole budget for a
  # response that had already arrived, which is the "frame recv failed:
  # timeout" this file has been chased by. Skipped frames go back into
  # `pending` so the next read sees them.
  defp recv_until_settings_ack(sock, ps, skipped \\ []) do
    case recv_one_frame(sock, ps) do
      {{:settings, true, _}, ps} ->
        %{ps | pending: Enum.reverse(skipped) ++ ps.pending}

      {other, ps} ->
        recv_until_settings_ack(sock, ps, [other | skipped])
    end
  end

  defp drain_body(sock, ps, sid, acc) do
    {frame, ps} = recv_one_frame(sock, ps)

    case frame do
      {:data, ^sid, true, payload, _} -> acc <> payload
      {:data, ^sid, false, payload, _} -> drain_body(sock, ps, sid, acc <> payload)
      _other -> drain_body(sock, ps, sid, acc)
    end
  end

  test "an upgrade that returns early names itself instead of timing out blind" do
    # Pins the diagnostic in `check_upgrade_still_serving!/0`. `execute_upgrade/6`
    # can stop answering by RETURNING an error, not only by crashing, and the
    # process then exits `:normal` — which the exit clause ignores on purpose.
    # Before this was handled, that case spent the whole 30s budget and reported
    # "frame recv failed: timeout", discarding the reason. Without a test the
    # gap reopens silently, because the happy path never reaches this code.
    Process.flag(:trap_exit, true)
    {client_sock, _server_sock} = loopback_pair()

    send(self(), {:upgrade_done, {:error, :upstream_unreachable}})

    assert_raise RuntimeError, ~r/returned .* without serving the stream/, fn ->
      recv_one_frame(client_sock, peer_state())
    end
  end

  test "a stream 1 answered before the SETTINGS ack is not lost on the way to it" do
    # The ordering trap this file kept tripping over, made deterministic: an
    # upstream that REFUSES is answered in microseconds, so stream 1's response
    # is on the wire before the client's SETTINGS — and therefore before the
    # proxy's ACK — every time. With the happy-path upstream the same ordering
    # happens only under load, which is why this arrived as a rare, blind
    # "frame recv failed: timeout" instead of a reproducible failure.
    #
    # The proxy is not on trial here (it answers, promptly and correctly); the
    # read path is. `recv_until_settings_ack/3` must hand back what it read on
    # the way to the ack rather than dropping it.
    Process.flag(:trap_exit, true)

    # A port nothing listens on: bind, read the number, close.
    {:ok, probe} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, dead_port} = :inet.port(probe)
    :ok = :gen_tcp.close(probe)

    {client_sock, server_sock} = loopback_pair()
    parent = self()

    parsed = %{
      method: "GET",
      path: "/upgraded",
      headers: [
        {"host", "127.0.0.1:#{dead_port}"},
        {"connection", "Upgrade, HTTP2-Settings"},
        {"upgrade", "h2c"},
        {"http2-settings", Base.url_encode64(<<0x3::16, 100::32>>, padding: false)}
      ]
    }

    upgrade_pid =
      spawn_link(fn ->
        receive do
          :start ->
            result =
              H2cUpgrade.execute_upgrade(
                server_sock,
                parsed,
                <<>>,
                Ecto.UUID.generate(),
                upstream_scheme: :http,
                client_ip: "127.0.0.1"
              )

            send(parent, {:upgrade_done, result})
        end
      end)

    :ok = :gen_tcp.controlling_process(server_sock, upgrade_pid)
    send(upgrade_pid, :start)

    {:ok, response_101} = :gen_tcp.recv(client_sock, 0, 30_000)
    assert response_101 =~ "HTTP/1.1 101 Switching Protocols"
    :ok = :gen_tcp.send(client_sock, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")

    ps = peer_state(upgrade_pid)
    {{:settings, false, _}, ps} = recv_one_frame(client_sock, ps)
    {{:window_update, 0, _}, ps} = recv_one_frame(client_sock, ps)

    :ok = :gen_tcp.send(client_sock, encode_frame(0x4, 0, 0, <<>>))
    :ok = :gen_tcp.send(client_sock, encode_frame(0x4, 0x1, 0, <<>>))

    # The response is already on the wire at this point; reaching the ack must
    # not consume it.
    ps = recv_until_settings_ack(client_sock, ps)

    {{:headers, 1, _end?, true, block}, ps} = recv_content_frame(client_sock, ps)

    {:ok, decoded, _} = H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), block)
    assert {":status", "502"} in decoded

    assert drain_body(client_sock, ps, 1, "") =~ "Upstream connect failed"
  end

  test "h2c upgrade: 101 → preface → stream 1 → upstream → response" do
    Process.flag(:trap_exit, true)
    {bandit_sup, upstream_port} = start_bandit()

    on_exit(fn ->
      if Process.alive?(bandit_sup) do
        try do
          Supervisor.stop(bandit_sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    {client_sock, server_sock} = loopback_pair()
    parent = self()

    parsed = %{
      method: "GET",
      path: "/upgraded",
      headers: [
        {"host", "127.0.0.1:#{upstream_port}"},
        {"connection", "Upgrade, HTTP2-Settings"},
        {"upgrade", "h2c"},
        {"http2-settings", Base.url_encode64(<<0x3::16, 100::32>>, padding: false)}
      ]
    }

    # gen_tcp.controlling_process must be called by the current owner.
    # spawn first, then transfer ownership from the test process, then
    # signal the child to start.
    upgrade_pid =
      spawn_link(fn ->
        receive do
          :start ->
            result =
              H2cUpgrade.execute_upgrade(
                server_sock,
                parsed,
                <<>>,
                Ecto.UUID.generate(),
                upstream_scheme: :http,
                client_ip: "127.0.0.1"
              )

            send(parent, {:upgrade_done, result})
        end
      end)

    :ok = :gen_tcp.controlling_process(server_sock, upgrade_pid)
    send(upgrade_pid, :start)

    # Step 1: client reads the 101 response.
    {:ok, response_101} = :gen_tcp.recv(client_sock, 0, 30_000)
    assert response_101 =~ "HTTP/1.1 101 Switching Protocols"
    assert response_101 =~ ~r/Upgrade:\s*h2c/i

    # Step 2: client sends the H2 preface.
    :ok = :gen_tcp.send(client_sock, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")

    # Step 3: the proxy (now inside H2HolderCodec) sends its server SETTINGS
    # and a connection-level WINDOW_UPDATE. Drain them.
    ps = peer_state(upgrade_pid)
    {{:settings, false, _}, ps} = recv_one_frame(client_sock, ps)
    {{:window_update, 0, _}, ps} = recv_one_frame(client_sock, ps)

    # Step 4: ack the proxy's settings, send our own settings. The proxy may
    # interleave an unsolicited SETTINGS update before its ack — the
    # StreamBudget governor grows max_concurrent_streams from the
    # conservative initial value on its own schedule (legal H2; timing-
    # dependent under load) — so skip frames until the ack arrives.
    :ok = :gen_tcp.send(client_sock, encode_frame(0x4, 0, 0, <<>>))
    :ok = :gen_tcp.send(client_sock, encode_frame(0x4, 0x1, 0, <<>>))
    ps = recv_until_settings_ack(client_sock, ps)

    # Step 5: read stream 1 response HEADERS + DATA — the originating
    # request was injected as stream 1 and forwarded upstream.
    {{:headers, 1, _end?, true, response_block}, ps} = recv_content_frame(client_sock, ps)

    {:ok, decoded, _} =
      H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), response_block)

    assert {":status", "200"} in decoded
    assert Enum.any?(decoded, fn {k, v} -> k == "x-path" and v == "/upgraded" end)

    body = drain_body(client_sock, ps, 1, "")
    assert body == "upgraded-h2c-ok"

    :gen_tcp.close(client_sock)
    assert_receive {:upgrade_done, _}, 5_000
  end
end
