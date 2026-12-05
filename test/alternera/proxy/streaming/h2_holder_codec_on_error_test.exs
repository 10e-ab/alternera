defmodule Alternera.Proxy.Streaming.H2HolderCodecOnErrorTest do
  @moduledoc """
  FR-097 on the HTTP/2 door after the stream is promoted: an upstream that
  fails before the response head reached the client (it resets the stream,
  its connection closes, or, through the H1 bridge, it sends no head in
  time or closes) reaches the matched pipeline's On error, which answers
  the client. The recording keeps the upstream failure as the row's
  termination beside the pipeline's answer. Without an On error, or once
  the head has gone to the client, the codec ends the stream as before.

  Harness: `H2TestClient` against a port-0 Bandit upstream that reports and
  waits, a frame-scripted h2c upstream that resets, and a raw HTTP/1.1
  upstream for the bridge.
  """
  use ExUnit.Case, async: true

  import Alternera.H2TestClient

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.Streaming.H2FrameRouter
  alias Alternera.Proxy.Streaming.H2HolderRegistry
  alias Alternera.Proxy.Streaming.H2HpackCodecPair
  alias Alternera.TrafficRepo

  # RFC 9113 §7
  @internal_error 0x2

  # The read timeout the D5 and bridge timeout tests wait out (see
  # `tenant_with_read_timeout/2`).
  @short_read_timeout_ms 250

  setup do
    # Private ownership: the module is async. The codec runs in the test's
    # tree (`H2TestClient.connect/2`), and the holder, the bridge translator
    # and the recording take on its `$callers`, so the connections and the
    # `ScopedEnv` overrides below reach them.
    Alternera.TestHelpers.checkout_proxy_repos!(shared: false)

    # Each test has a tenant of its own, so no holder is shared with another
    # test; stop the ones this test's streams opened.
    test_pid = self()
    on_exit(fn -> stop_own_holders(test_pid) end)
    :ok
  end

  defp stop_own_holders(test_pid) do
    H2HolderRegistry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.filter(&(test_pid in Alternera.ScopedEnv.callers_of(&1)))
    |> Enum.each(fn pid ->
      try do
        GenServer.stop(pid, :normal, 1_000)
      catch
        :exit, _ -> :ok
      end
    end)
  end

  # Holds the request until released (or the test ends), then answers 200.
  # Reports to the test process given as the plug's options.
  defmodule HeldPlug do
    @behaviour Plug

    @impl Plug
    def init(test_pid), do: test_pid

    @impl Plug
    def call(conn, test_pid) do
      send(test_pid, {:upstream_has_request, self()})

      receive do
        :respond -> :ok
      after
        5_000 -> :ok
      end

      Plug.Conn.send_resp(conn, 200, "released")
    end
  end

  # Sends the head and a first chunk, then holds the rest. Reports to the
  # test process given as the plug's options.
  defmodule StreamingPlug do
    @behaviour Plug

    @impl Plug
    def init(test_pid), do: test_pid

    @impl Plug
    def call(conn, test_pid) do
      conn = Plug.Conn.send_chunked(conn, 200)
      {:ok, conn} = Plug.Conn.chunk(conn, "first")
      send(test_pid, {:upstream_sent_head, self()})

      receive do
        :respond -> :ok
      after
        5_000 -> :ok
      end

      conn
    end
  end

  defp tenant(attrs \\ %{}), do: Alternera.TestHelpers.create_tenant(attrs)

  # A tenant that leaves `read_timeout_ms` to the installation default, with
  # that default cut to `ms` for this test's process tree (`ScopedEnv`, which
  # `Defaults.pool_defaults/0` reads `:outbound` through). A tenant's own
  # value cannot go below 1 s (the attribute's constraint), and each test
  # that waited one out cost a second; the timer and its outcome are the same
  # at any length.
  defp tenant_with_read_timeout(ms, attrs \\ %{}) do
    outbound = Alternera.ScopedEnv.get(:outbound, [])
    Alternera.ScopedEnv.put_test_override(:outbound, Keyword.put(outbound, :read_timeout_ms, ms))

    tenant = tenant(attrs)
    nil = tenant.read_timeout_ms
    tenant
  end

  # A pipeline matching the loopback upstream whose On error answers with
  # the error's status and type.
  defp on_error_pipeline!(tenant) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "answers upstream failures",
      host_pattern: "127.0.0.1",
      enabled: true,
      # The Implementation calls the upstream; its failures reach On error.
      implementation: [%{"id" => "upstream", "type" => "upstream"}],
      on_error: [
        %{
          "plugin" => "respond",
          "settings" => %{
            "status" => "${error.status}",
            "body" => "${error.type}",
            "content_type" => "text/plain"
          }
        }
      ]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp connect_recording(tenant), do: connect(tenant.id, auth_info: %{})

  # The response on `sid`: `{:answer, status, body}` or `{:rst, code}`.
  defp await_outcome(conn, sid) do
    case await_outcome_with_headers(conn, sid) do
      {:answer, status, body, _headers} -> {:answer, status, body}
      other -> other
    end
  end

  defp await_outcome_with_headers(conn, sid) do
    case recv_content_frame(conn) do
      {{:rst_stream, ^sid, code}, _conn} ->
        {:rst, code}

      {{:headers, ^sid, end_stream?, true, block}, conn} ->
        {:ok, decoded, hpack} = H2HpackCodecPair.decode(conn.hpack, block)
        conn = %{conn | hpack: hpack}
        status = Enum.find_value(decoded, fn {k, v} -> if k == ":status", do: v end)
        {body, _conn} = if end_stream?, do: {"", conn}, else: drain_body(conn, sid, "")
        {:answer, status, body, decoded}

      {_other, conn} ->
        await_outcome_with_headers(conn, sid)
    end
  end

  defp fetch_row(tenant_id, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT status_code, termination, termination_reason, answered_by, upstream, on_error, " <>
             "response_headers FROM http_exchanges WHERE tenant_id = $1 ORDER BY id DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[status, termination, reason, answered_by, upstream, on_error, headers]]}} ->
        %{
          status: status,
          termination: termination,
          reason: reason,
          answered_by: answered_by,
          upstream: upstream,
          on_error: on_error,
          response_headers: headers
        }

      _ when attempts > 0 ->
        Process.sleep(30)
        fetch_row(tenant_id, attempts - 1)

      other ->
        flunk("no exchange row recorded: #{inspect(other)}")
    end
  end

  describe "the upstream connection closes" do
    test "before the head: On error answers; the row keeps the closed upstream" do
      tenant = tenant()
      on_error_pipeline!(tenant)
      {sup, port} = start_owned_bandit(HeldPlug)
      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/held"))

      assert_receive {:upstream_has_request, _plug}, 5_000
      Supervisor.stop(sup, :normal, 1_000)

      assert {:answer, "502", "connection", headers} = await_outcome_with_headers(conn, 1)
      # The head carries the answer's length, and no Connection (HTTP/2).
      assert {"content-length", "10"} in headers
      refute Enum.any?(headers, fn {k, _v} -> k == "connection" end)

      row = fetch_row(tenant.id)
      assert row.status == 502
      assert row.answered_by == "pipeline"
      assert row.termination == "upstream_aborted"
      assert row.reason == "upstream_closed"
      assert row.upstream == "failed"
      assert row.on_error == "answered"
      assert row.response_headers["content-length"] == "10"
    end

    test "before the head, with no On error: the stream is reset as before" do
      tenant = tenant()
      {sup, port} = start_owned_bandit(HeldPlug)
      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/held"))

      assert_receive {:upstream_has_request, _plug}, 5_000
      Supervisor.stop(sup, :normal, 1_000)

      assert {:rst, @internal_error} = await_outcome(conn, 1)
    end

    test "after the head: no second head, the stream is reset" do
      tenant = tenant()
      on_error_pipeline!(tenant)
      {sup, port} = start_owned_bandit(StreamingPlug)
      conn = connect_recording(tenant)
      conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/stream"))

      assert_receive {:upstream_sent_head, _plug}, 5_000
      {{:headers, 1, false, true, _block}, conn} = recv_content_frame(conn)
      Supervisor.stop(sup, :normal, 1_000)

      assert reset_after_data(conn, 1) == @internal_error
      assert fetch_row(tenant.id).status == 200
    end
  end

  describe "an HTTP/2 upstream that sends no head within the read timeout (D5)" do
    test "On error answers 504 timeout; the row keeps the timeout" do
      tenant = tenant_with_read_timeout(@short_read_timeout_ms)
      on_error_pipeline!(tenant)
      {_sup, port} = start_owned_bandit(HeldPlug)
      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/silent"))

      assert_receive {:upstream_has_request, plug}, 5_000
      started = System.monotonic_time(:millisecond)
      assert {:answer, "504", "timeout"} = await_outcome(conn, 1)
      assert System.monotonic_time(:millisecond) - started < 4_000
      send(plug, :respond)

      row = fetch_row(tenant.id)
      assert row.status == 504
      assert row.answered_by == "pipeline"
      assert row.termination == "upstream_aborted"
      assert row.reason == "upstream_timeout"
    end

    test "a Respond with a literal status still reads the error's status" do
      tenant = tenant_with_read_timeout(@short_read_timeout_ms)

      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "literal status",
        host_pattern: "127.0.0.1",
        enabled: true,
        implementation: [%{"id" => "upstream", "type" => "upstream"}],
        on_error: [
          %{
            "plugin" => "respond",
            "settings" => %{"status" => 503, "body" => "h2 ${error.type} ${error.status}"}
          }
        ]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      {_sup, port} = start_owned_bandit(HeldPlug)
      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/silent"))

      assert_receive {:upstream_has_request, plug}, 5_000
      assert {:answer, "503", body} = await_outcome(conn, 1)
      send(plug, :respond)
      assert body == "h2 timeout 504"
    end

    test "with no On error the proxy answers 504" do
      tenant = tenant_with_read_timeout(@short_read_timeout_ms)
      {_sup, port} = start_owned_bandit(HeldPlug)
      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/silent"))

      assert_receive {:upstream_has_request, plug}, 5_000
      assert {:answer, "504", body} = await_outcome(conn, 1)
      assert body =~ "no response head within the read timeout"
      send(plug, :respond)

      row = fetch_row(tenant.id)
      assert row.status == 504
      assert row.answered_by == nil
      assert row.reason == "upstream_timeout"
      assert row.upstream == "failed"
      assert row.on_error == nil
    end

    test "a head within the timeout stops the timer" do
      # Longer than the others: the head has to beat it to the client.
      tenant = tenant_with_read_timeout(500)
      {_sup, port} = start_owned_bandit(StreamingPlug)
      conn = connect_recording(tenant)
      conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/stream"))

      assert_receive {:upstream_sent_head, plug}, 5_000
      {{:headers, 1, false, true, _block}, conn} = recv_content_frame(conn)

      # Past the timeout (twice over): the stream is still open, no 504 and
      # no reset.
      Process.sleep(1_000)
      send(plug, :respond)
      assert {_conn, _body} = drain_body(conn, 1, "")
    end
  end

  describe "the dial fails (before promotion, phase 1's site)" do
    test "the answered row keeps the unreachable upstream as its termination" do
      tenant = tenant()
      on_error_pipeline!(tenant)
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      :ok = :gen_tcp.close(listener)

      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/nobody"))

      assert {:answer, "502", "connection"} = await_outcome(conn, 1)

      row = fetch_row(tenant.id)
      assert row.answered_by == "pipeline"
      assert row.termination == "upstream_aborted"
      assert row.reason == "upstream_unreachable"
      assert row.upstream == "failed"
      assert row.on_error == "answered"
    end
  end

  describe "the SSRF guard refuses the address" do
    # The same On error type the H1 forwarder gives this refusal, so a
    # pipeline matches it the same way whichever codec dialed.
    test "On error answers 502 blocked; the row says the address was refused" do
      tenant = tenant()
      on_error_pipeline!(tenant)

      # No allowlist for this test's tree (`SsrfAllowlist.configured/0`
      # reads it through `ScopedEnv`), so the guard refuses the loopback.
      Alternera.ScopedEnv.put_test_override(:ssrf_connect_allowlist, [])
      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:9", "/refused"))

      assert {:answer, "502", "blocked"} = await_outcome(conn, 1)

      row = fetch_row(tenant.id)
      assert row.termination == "proxy_refused"
      assert row.reason == "refused_address"
      assert row.upstream == "not_called"
      assert row.on_error == "answered"
    end
  end

  describe "the upstream resets the stream before the head" do
    test "On error answers 502 connection; the row says the upstream reset it" do
      tenant = tenant()
      on_error_pipeline!(tenant)
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      parent = self()
      spawn_link(fn -> resetting_upstream(listener, parent) end)

      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/reset"))

      assert {:answer, "502", "connection"} = await_outcome(conn, 1)

      row = fetch_row(tenant.id)
      assert row.status == 502
      assert row.answered_by == "pipeline"
      assert row.termination == "upstream_aborted"
      assert row.reason == "upstream_reset"
      assert row.upstream == "failed"
      assert row.on_error == "answered"
    end
  end

  describe "through the H1 bridge" do
    test "no response head within the read timeout: On error answers 504 timeout" do
      tenant =
        tenant_with_read_timeout(@short_read_timeout_ms, %{
          allowed_outbound_protocols: [:http1, :https1]
        })

      on_error_pipeline!(tenant)
      port = h1_upstream(:hold)
      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/slow"))

      assert {:answer, "504", "timeout"} = await_outcome(conn, 1)

      row = fetch_row(tenant.id)
      assert row.status == 504
      assert row.answered_by == "pipeline"
      assert row.termination == "upstream_aborted"
      assert row.reason == "upstream_timeout"
    end

    test "the upstream closes before a head: On error answers 502 connection" do
      tenant = tenant(%{allowed_outbound_protocols: [:http1, :https1]})
      on_error_pipeline!(tenant)
      port = h1_upstream(:close)
      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/closes"))

      assert {:answer, "502", "connection"} = await_outcome(conn, 1)
      assert fetch_row(tenant.id).answered_by == "pipeline"
    end

    # As the H1 door answers it: a 502, not a reset the client cannot read.
    test "with no On error the bridge answers 502" do
      tenant = tenant(%{allowed_outbound_protocols: [:http1, :https1]})
      port = h1_upstream(:close)
      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/closes"))

      assert {:answer, "502", body} = await_outcome(conn, 1)
      assert body =~ "connection closed by upstream"

      row = fetch_row(tenant.id)
      assert row.status == 502
      assert row.answered_by == nil
      assert row.termination == "upstream_aborted"
      assert row.reason == "upstream_closed"
    end
  end

  describe "the row's upstream and on_error" do
    defp pipeline!(tenant, sections) do
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "upstream outcome",
            host_pattern: "127.0.0.1",
            enabled: true
          },
          sections
        )
        |> Alternera.PipelineFactory.to_flow()
        # The On error only pipelines call the upstream.
        |> Map.put_new(:implementation, [%{"id" => "upstream", "type" => "upstream"}])
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    defp set_header,
      do: %{
        "plugin" => "rewrite",
        "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-Seen" => "1"}}]}
      }

    defp closed_port do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listener)
      :ok = :gen_tcp.close(listener)
      port
    end

    test "an upstream that answers is called" do
      tenant = tenant()
      {_sup, port} = start_owned_bandit(HeldPlug)
      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/held"))

      assert_receive {:upstream_has_request, plug}, 5_000
      send(plug, :respond)
      assert {:answer, "200", "released"} = await_outcome(conn, 1)

      assert %{upstream: "called", on_error: nil} = fetch_row(tenant.id)
    end

    test "a Respond on the request never calls the upstream" do
      tenant = tenant()

      pipeline!(tenant, %{
        on_receive: [%{"plugin" => "respond", "settings" => %{"status" => 201, "body" => "here"}}]
      })

      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:#{closed_port()}", "/local"))

      assert {:answer, "201", "here"} = await_outcome(conn, 1)

      assert %{upstream: "not_called", on_error: nil, answered_by: "pipeline"} =
               fetch_row(tenant.id)
    end

    test "the dial fails and On error runs without answering" do
      tenant = tenant()
      pipeline!(tenant, %{on_error: [set_header()]})
      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:#{closed_port()}", "/nobody"))

      assert {:answer, "502", _body} = await_outcome(conn, 1)

      assert %{
               upstream: "failed",
               on_error: "ran",
               answered_by: nil,
               reason: "upstream_unreachable"
             } =
               fetch_row(tenant.id)
    end

    test "the upstream closes before the head and On error runs without answering" do
      tenant = tenant()
      pipeline!(tenant, %{on_error: [set_header()]})
      {sup, port} = start_owned_bandit(HeldPlug)
      conn = connect_recording(tenant)
      _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/held"))

      assert_receive {:upstream_has_request, _plug}, 5_000
      Supervisor.stop(sup, :normal, 1_000)
      assert {:rst, @internal_error} = await_outcome(conn, 1)

      assert %{upstream: "failed", on_error: "ran", answered_by: nil} = fetch_row(tenant.id)
    end
  end

  # The code of the RST_STREAM that ends `sid` after its DATA.
  defp reset_after_data(conn, sid) do
    case recv_content_frame(conn) do
      {{:rst_stream, ^sid, code}, _conn} -> code
      {{:headers, ^sid, _, _, _}, _conn} -> flunk("a second response head was sent")
      {_frame, conn} -> reset_after_data(conn, sid)
    end
  end

  # An h2c upstream that reads the request HEADERS and resets the stream
  # with INTERNAL_ERROR before sending any head; the socket stays open, so
  # the holder sees the reset and not a closed connection.
  defp resetting_upstream(listener, parent) do
    {:ok, sock} = :gen_tcp.accept(listener, 5_000)
    {:ok, _preface} = :gen_tcp.recv(sock, 24, 5_000)
    :ok = :gen_tcp.send(sock, frame(0x4, 0x0, 0, <<>>))
    :ok = :gen_tcp.send(sock, frame(0x4, 0x1, 0, <<>>))
    sid = await_headers(sock, H2FrameRouter.new(), [])
    :ok = :gen_tcp.send(sock, frame(0x3, 0x0, sid, <<@internal_error::32>>))
    send(parent, :upstream_reset_sent)

    receive do
      :never -> :ok
    end
  end

  defp await_headers(_sock, _router, [{:headers, sid, _, _, _} | _]), do: sid
  defp await_headers(sock, router, [_frame | rest]), do: await_headers(sock, router, rest)

  defp await_headers(sock, router, []) do
    {:ok, bytes} = :gen_tcp.recv(sock, 0, 5_000)
    {:ok, frames, router} = H2FrameRouter.feed(router, bytes)
    await_headers(sock, router, frames)
  end

  defp frame(type, flags, sid, payload),
    do: <<byte_size(payload)::24, type::8, flags::8, 0::1, sid::31, payload::binary>>

  # A port-0 Bandit upstream the test can stop, killing the holder's
  # connection (as in `H2HolderCodecTerminationTest`).
  defp start_owned_bandit(plug) do
    {:ok, sup} =
      Bandit.start_link(
        plug: {plug, self()},
        scheme: :http,
        port: 0,
        ip: {127, 0, 0, 1},
        thousand_island_options: [num_acceptors: 1]
      )

    on_exit(fn ->
      if Process.alive?(sup) do
        try do
          Supervisor.stop(sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    listener =
      sup
      |> Supervisor.which_children()
      |> Enum.find_value(fn
        {:listener, pid, _, _} -> pid
        _ -> nil
      end) || raise "listener not found"

    {_ip, port} = ThousandIsland.Listener.listener_info(listener)
    {sup, port}
  end

  # A raw HTTP/1.1 upstream for the bridge: it reads a request, then holds
  # the connection without answering (`:hold`) or closes it (`:close`).
  defp h1_upstream(mode) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      {:ok, _request} = :gen_tcp.recv(sock, 0, 5_000)

      case mode do
        :close ->
          :gen_tcp.close(sock)

        :hold ->
          receive do
            :never -> :ok
          end
      end
    end)

    port
  end
end
