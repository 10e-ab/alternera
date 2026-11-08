defmodule AlterneraProxy.Proxy.Streaming.H2HolderCodecTerminationTest do
  @moduledoc """
  Feature 038 on the HTTP/2 codec: a client RST_STREAM, an inbound connection
  teardown, an upstream that dies, and a proxy-sent protocol-error reset each
  record WHO ended the exchange, WHERE, and WHY — with the reset code kept and
  the row landing even when the tenant's recording is paused (FR-007).

  Harness: `H2TestClient` over a loopback pair against a port-0 Bandit
  upstream whose plug reports back to the test and waits to be released, so
  "the head was / was not sent yet" is controlled rather than raced.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.H2TestClient

  alias AlterneraProxy.Proxy.Streaming.H2HolderRegistry
  alias AlterneraProxy.Proxy.Streaming.H2HpackCodecPair
  alias AlterneraProxy.RateLimiting.RateLimitChecker
  alias AlterneraProxy.TrafficRepo

  @gate :h2_termination_gate

  # RFC 9113 §7
  @cancel 0x8

  setup do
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

    AlterneraProxy.TestHelpers.register_gate!(@gate)
    tenant = AlterneraProxy.TestHelpers.create_tenant(%{})
    %{tenant: tenant}
  end

  # Holds the request until released, then answers 200.
  defmodule HeldPlug do
    @behaviour Plug
    @gate :h2_termination_gate

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      send(@gate, {:upstream_has_request, self()})

      receive do
        :respond -> :ok
      after
        5_000 -> :ok
      end

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "released")
    end
  end

  # Sends the head and a first chunk at once, then holds the rest.
  defmodule StreamingPlug do
    @behaviour Plug
    @gate :h2_termination_gate

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      conn =
        conn
        |> Plug.Conn.put_resp_content_type("application/octet-stream")
        |> Plug.Conn.send_chunked(200)

      {:ok, conn} = Plug.Conn.chunk(conn, :binary.copy("a", 4_096))
      send(@gate, {:upstream_sent_head, self()})

      receive do
        :respond -> :ok
      after
        5_000 -> :ok
      end

      case Plug.Conn.chunk(conn, "tail") do
        {:ok, conn} -> conn
        {:error, _} -> conn
      end
    end
  end

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 1_000_000)

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.send_resp(200, "echo:" <> body)
    end
  end

  defp connect_recording(tenant, opts \\ []) do
    # `H2TestClient.connect/2` disables recording by default.
    connect(tenant.id, Keyword.merge([auth_info: %{}], opts))
  end

  defp rst_frame(sid, code), do: encode_frame(0x3, 0, sid, <<code::32>>)

  defp fetch_row(tenant_id, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT status_code, termination, termination_phase, termination_reason, " <>
             "response_body_size, response_delivered_bytes, response_advertised_bytes " <>
             "FROM http_exchanges WHERE tenant_id = $1 ORDER BY id DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[status, disp, phase, reason, size, delivered, advertised]]}} ->
        %{
          status_code: status,
          termination: disp,
          termination_phase: phase,
          termination_reason: reason,
          response_body_size: size,
          response_delivered_bytes: delivered,
          response_advertised_bytes: advertised
        }

      _ when attempts > 0 ->
        Process.sleep(30)
        fetch_row(tenant_id, attempts - 1)

      other ->
        flunk("no exchange row recorded: #{inspect(other)}")
    end
  end

  defp row_count(tenant_id) do
    {:ok, %{rows: [[n]]}} =
      TrafficRepo.query("SELECT count(*) FROM http_exchanges WHERE tenant_id = $1", [
        Ecto.UUID.dump!(tenant_id)
      ])

    n
  end

  test "(a) client RST_STREAM(CANCEL) after the head ⇒ 200, client_aborted, response_body, rst_stream_cancel",
       %{tenant: tenant} do
    port = start_bandit(StreamingPlug)
    conn = connect_recording(tenant)
    conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/stream"))

    assert_receive {:upstream_sent_head, _plug}, 5_000
    {{:headers, 1, false, true, _block}, _conn} = recv_content_frame(conn)

    :ok = :gen_tcp.send(conn.sock, rst_frame(1, @cancel))

    row = fetch_row(tenant.id)
    assert row.status_code == 200
    assert row.termination == "client_aborted"
    assert row.termination_phase == "response_body"
    assert row.termination_reason == "rst_stream_cancel"
  end

  test "(b) FR-007: the RST row lands even under a manual recording pause", %{tenant: tenant} do
    RateLimitChecker.manual_pause(tenant.id, :http)
    on_exit(fn -> RateLimitChecker.manual_resume(tenant.id, :http) end)

    port = start_bandit(StreamingPlug)
    conn = connect_recording(tenant)
    conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/paused"))

    assert_receive {:upstream_sent_head, _plug}, 5_000
    {{:headers, 1, false, true, _block}, _conn} = recv_content_frame(conn)

    :ok = :gen_tcp.send(conn.sock, rst_frame(1, @cancel))

    row = fetch_row(tenant.id)
    assert row.termination == "client_aborted"
    assert row.termination_reason == "rst_stream_cancel"
  end

  test "(c) client RST_STREAM before any head ⇒ nil status, awaiting_response_head", %{
    tenant: tenant
  } do
    port = start_bandit(HeldPlug)
    conn = connect_recording(tenant)
    _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/held"))

    assert_receive {:upstream_has_request, plug}, 5_000
    :ok = :gen_tcp.send(conn.sock, rst_frame(1, @cancel))

    row = fetch_row(tenant.id)
    send(plug, :respond)

    assert row.status_code == nil
    assert row.termination == "client_aborted"
    assert row.termination_phase == "awaiting_response_head"
    assert row.termination_reason == "rst_stream_cancel"
  end

  test "(d) client RST_STREAM while still uploading ⇒ request_body", %{tenant: tenant} do
    port = start_bandit(EchoPlug)
    conn = connect_recording(tenant)

    headers = post_headers("127.0.0.1:#{port}", "/upload") ++ [{"content-length", "100000"}]

    {:ok, block, _hpack} =
      H2HpackCodecPair.encode(conn.hpack, headers)

    # HEADERS without END_STREAM, one DATA frame without END_STREAM, then RST.
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x1, 0x4, 1, block))
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x0, 0x0, 1, :binary.copy("u", 1_000)))
    Process.sleep(200)
    :ok = :gen_tcp.send(conn.sock, rst_frame(1, @cancel))

    row = fetch_row(tenant.id)
    assert row.status_code == nil
    assert row.termination == "client_aborted"
    assert row.termination_phase == "request_body"
    assert row.termination_reason == "rst_stream_cancel"
  end

  test "(e) inbound connection closed with a stream open ⇒ client_aborted, inbound_closed", %{
    tenant: tenant
  } do
    port = start_bandit(HeldPlug)
    conn = connect_recording(tenant)
    _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/held"))

    assert_receive {:upstream_has_request, plug}, 5_000
    :gen_tcp.close(conn.sock)

    row = fetch_row(tenant.id)
    send(plug, :respond)

    assert row.status_code == nil
    assert row.termination == "client_aborted"
    assert row.termination_phase == "awaiting_response_head"
    assert row.termination_reason == "inbound_closed"
  end

  test "(f) upstream connection dies mid-stream ⇒ upstream_aborted, upstream_closed", %{
    tenant: tenant
  } do
    {sup, port} = start_owned_bandit(StreamingPlug)
    conn = connect_recording(tenant)
    conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/dies"))

    assert_receive {:upstream_sent_head, _plug}, 5_000
    {{:headers, 1, false, true, _block}, _conn} = recv_content_frame(conn)

    # Kill the whole upstream: the holder sees the connection close and RSTs
    # every stream routed through it.
    Supervisor.stop(sup, :normal, 1_000)

    row = fetch_row(tenant.id)
    assert row.status_code == 200
    assert row.termination == "upstream_aborted"
    assert row.termination_phase == "response_body"
    assert row.termination_reason == "upstream_closed"
  end

  test "(g) a proxy-sent protocol-error reset ⇒ proxy_refused, protocol_error", %{tenant: tenant} do
    port = start_bandit(HeldPlug)
    conn = connect_recording(tenant)
    _conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/held"))
    assert_receive {:upstream_has_request, plug}, 5_000

    # WINDOW_UPDATE with a zero increment on the open stream ⇒ the codec
    # answers RST_STREAM(PROTOCOL_ERROR) and releases the stream.
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x8, 0, 1, <<0::32>>))

    row = fetch_row(tenant.id)
    send(plug, :respond)

    assert row.status_code == nil
    assert row.termination == "proxy_refused"
    assert row.termination_reason == "protocol_error"
  end

  # 256 KiB against the client's default 65,535-byte window, which this test
  # client never replenishes: the codec queues the remainder (`pending_send`),
  # and a client RST then drops it. Those bytes were RECEIVED from upstream
  # but never DELIVERED (feature 038, step 2).
  defmodule BigPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      conn
      |> Plug.Conn.put_resp_content_type("application/octet-stream")
      |> Plug.Conn.send_resp(200, :binary.copy("b", 262_144))
    end
  end

  test "(i) bytes queued behind a stalled window count as received, not delivered", %{
    tenant: tenant
  } do
    port = start_bandit(BigPlug)
    conn = connect_recording(tenant)
    conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/big"))

    {{:headers, 1, false, true, _block}, _conn} = recv_content_frame(conn)
    # Let the codec pull the body from upstream and fill the window.
    Process.sleep(300)
    :ok = :gen_tcp.send(conn.sock, rst_frame(1, @cancel))

    row = fetch_row(tenant.id)
    assert row.termination == "client_aborted"
    assert row.response_advertised_bytes == 262_144
    assert row.response_delivered_bytes <= 65_535
    assert row.response_delivered_bytes < row.response_body_size
  end

  test "(i2) window-queued bytes are undelivered on CONNECTION teardown too", %{tenant: tenant} do
    # Same accounting as (i), but reached through `cleanup_streams/2` instead
    # of `release_stream/3`: the client vanishes with the stream still open,
    # so the codec tears the whole connection down. That path omitted
    # `undelivered_bytes:` and recorded every window-queued byte as completed
    # — in exactly the abnormal case an operator is looking at.
    port = start_bandit(BigPlug)
    conn = connect_recording(tenant)
    conn = send_request(conn, 1, get_headers("127.0.0.1:#{port}", "/big"))

    {{:headers, 1, false, true, _block}, conn} = recv_content_frame(conn)
    # Let the codec pull the body from upstream and fill the client's window.
    Process.sleep(300)
    :gen_tcp.close(conn.sock)

    row = fetch_row(tenant.id)
    assert row.termination == "client_aborted"
    assert row.termination_reason == "inbound_closed"
    assert row.response_advertised_bytes == 262_144
    assert row.response_delivered_bytes < row.response_body_size
  end

  test "(h) a completed stream ⇒ delivered, no abort fields", %{tenant: tenant} do
    port = start_bandit(EchoPlug)
    conn = connect_recording(tenant)
    conn = send_request(conn, 1, post_headers("127.0.0.1:#{port}", "/echo"), "hi")
    {_conn, "200", "echo:hi", _decoded} = read_response(conn, 1)

    row = fetch_row(tenant.id)
    assert row.status_code == 200
    assert is_nil(row.termination)
    assert row.termination_phase == nil
    assert row.termination_reason == nil
    # Delivered in full: the pair agrees with the wire size.
    assert row.response_delivered_bytes == row.response_body_size
    assert row.response_advertised_bytes == row.response_body_size
    assert row_count(tenant.id) == 1
  end

  # Like `H2TestClient.start_bandit/1` but hands back the supervisor so a
  # test can kill the upstream mid-stream.
  defp start_owned_bandit(plug) do
    {:ok, sup} =
      Bandit.start_link(
        plug: plug,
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
        {:listener, p, _, _} -> p
        _ -> nil
      end) || raise "listener not found"

    {_ip, port} = ThousandIsland.Listener.listener_info(listener)
    {sup, port}
  end
end
