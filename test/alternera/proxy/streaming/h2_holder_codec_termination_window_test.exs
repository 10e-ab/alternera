defmodule Alternera.Proxy.Streaming.H2HolderCodecTerminationWindowTest do
  @moduledoc """
  Feature 038 on the HTTP/2 codec, step 2: bytes the codec received from the
  upstream and queued behind the client's stalled window are recorded as
  received, not delivered, whether a client RST_STREAM or a connection
  teardown ends the stream. The rest of the termination records are tested
  async in `H2HolderCodecTerminationTest`.
  """
  # async: false — each test gives the codec a fixed 300 ms to pull the
  # body from the upstream before the client leaves (nothing the client
  # sees marks it); a loaded async phase can stretch that pull past it.
  use ExUnit.Case, async: false

  import Alternera.H2TestClient

  alias Alternera.Proxy.Streaming.H2HolderRegistry
  alias Alternera.TrafficRepo

  # RFC 9113 §7
  @cancel 0x8

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!()
    test_pid = self()

    on_exit(fn ->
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
    end)

    tenant = Alternera.TestHelpers.create_tenant(%{})
    %{tenant: tenant}
  end

  defp connect_recording(tenant, opts \\ []) do
    # `H2TestClient.connect/2` disables recording by default.
    connect(tenant.id, Keyword.merge([auth_info: %{}], opts))
  end

  defp rst_frame(sid, code), do: encode_frame(0x3, 0, sid, <<code::32>>)

  defp fetch_row(tenant_id, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT termination, termination_reason, response_body_size, " <>
             "response_delivered_bytes, response_advertised_bytes " <>
             "FROM http_exchanges WHERE tenant_id = $1 ORDER BY id DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[disp, reason, size, delivered, advertised]]}} ->
        %{
          termination: disp,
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
end
