defmodule Alternera.Proxy.Streaming.H2MockWaitTimingTest do
  @moduledoc """
  A mock's wait over HTTP/2 runs in a task of its own
  (`H2HolderCodec.await_mock/5`), timed against the work around it: two
  delayed mocks on one connection overlap, and a PING is answered during a
  delay. The rest of the waits are tested async in `H2MockWaitTest`.
  """
  # async: false — each test bounds a wait of 200 ms by the clock (two in
  # under twice it, a PING in under half of it); a loaded async phase
  # stretches the work around the wait past those bounds.
  use ExUnit.Case, async: false

  import Alternera.H2TestClient

  alias Alternera.Testing.{MockConcurrency, Test, TestMatcher}

  @delay_ms 200

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts), do: Plug.Conn.send_resp(conn, 200, "upstream")
  end

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!()
    tenant = Alternera.TestHelpers.create_tenant()
    on_exit(fn -> TestMatcher.invalidate_for_tenant(tenant.id) end)
    {:ok, tenant: tenant, authority: "127.0.0.1:#{start_bandit({EchoPlug, []})}"}
  end

  defp mock!(tenant, path, attrs) do
    test =
      Test
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "mock #{path}",
            type: :mock,
            enabled: true,
            priority: 100,
            conditions: %{
              "1" => %{
                "type" => "path",
                "pattern" => path,
                "operator" => "equals",
                "enabled" => true
              }
            },
            status_code: 200,
            response_text_body: "stored"
          },
          attrs
        )
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
    test
  end

  defp await_ends(conn, []), do: conn

  defp await_ends(conn, sids) do
    case recv_content_frame(conn) do
      {{:data, sid, true, _payload, _size}, conn} -> await_ends(conn, sids -- [sid])
      {_frame, conn} -> await_ends(conn, sids)
    end
  end

  defp usage_reaches(test, expected, attempts \\ 200)

  defp usage_reaches(test, expected, 0),
    do: assert(MockConcurrency.usage(test.id) == expected)

  defp usage_reaches(test, expected, attempts) do
    if MockConcurrency.usage(test.id) != expected do
      Process.sleep(10)
      usage_reaches(test, expected, attempts - 1)
    end
  end

  defp elapsed_ms(started), do: System.monotonic_time(:millisecond) - started

  test "two delayed mocks on one connection overlap", ctx do
    mock = mock!(ctx.tenant, "/delayed", %{response_delay_ms: @delay_ms, concurrency_limit: 10})

    started = System.monotonic_time(:millisecond)
    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/delayed"))
    conn = send_request(conn, 3, get_headers(ctx.authority, "/delayed"))

    # Both in their delay at once: the limit counts streams, not connections.
    usage_reaches(mock, %{active: 2, queued: 0})

    await_ends(conn, [1, 3])
    assert elapsed_ms(started) < 2 * @delay_ms
  end

  test "a PING is answered during a delay", ctx do
    mock!(ctx.tenant, "/delayed", %{response_delay_ms: @delay_ms})

    conn = connect(ctx.tenant.id)
    conn = send_request(conn, 1, get_headers(ctx.authority, "/delayed"))

    started = System.monotonic_time(:millisecond)
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x6, 0, 0, "12345678"))
    conn = await_ping(conn, "12345678")
    assert elapsed_ms(started) < div(@delay_ms, 2)

    {_conn, "200", "stored", _headers} = read_response(conn, 1)
  end

  defp await_ping(conn, payload) do
    case recv_frame(conn) do
      {{:ping, true, ^payload}, conn} -> conn
      {{:settings, _ack, _}, conn} -> await_ping(conn, payload)
      {{:window_update, _sid, _}, conn} -> await_ping(conn, payload)
    end
  end
end
