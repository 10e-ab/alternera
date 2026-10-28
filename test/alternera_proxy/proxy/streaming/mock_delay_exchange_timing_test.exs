defmodule AlterneraProxy.Proxy.Streaming.MockDelayExchangeTimingTest do
  @moduledoc """
  A mock's configured response delay is slept inside `TestExecutor.execute/2`,
  which runs BEFORE the mock path starts its recording. `Recording.start_stream/1`
  used to stamp `started_at`/`started_mono` at call time, so the exchange was
  dated after the sleep and `response_time_us` covered only the tail: a 200ms
  mock was recorded as ~900µs, and `requested_at` was 200ms later than the
  moment the client actually sent the request.

  Both are now anchored to when the proxy had the request head.

  Note this is separate from `test_executions.execution_duration_us`, which
  deliberately EXCLUDES the delay — that number answers "what did the proxy
  spend", and the delay is reported beside it. The exchange answers "what did
  the client experience", so it must include it.
  """

  use AlterneraProxy.DataCase, async: true

  @moduletag :use_traffic_repo

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.Testing.{Test, TestMatcher}
  alias AlterneraProxy.TrafficRepo

  @delay_ms 150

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

    {:ok, client_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound_sock =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "inbound accept timeout"
      end

    task =
      Task.async(fn -> H1PoolForwarder.handle_connection(inbound_sock, opts) end)

    {client_sock, task}
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 3_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, :closed} -> acc
      {:error, _} -> acc
    end
  end

  defp await_recorded_exchange(tenant_id, attempts \\ 100) do
    result =
      TrafficRepo.query(
        """
        SELECT response_time_us, first_byte_response_time_us, request_body_received_us,
               requested_at, responded_at
        FROM http_exchanges WHERE tenant_id = $1 ORDER BY requested_at DESC LIMIT 1
        """,
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok,
       %{rows: [[response_time_us, first_byte_us, body_received_us, requested_at, responded_at]]}} ->
        {:ok, response_time_us, first_byte_us, body_received_us, requested_at, responded_at}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_recorded_exchange(tenant_id, attempts - 1)

      other ->
        {:error, other}
    end
  end

  # Guard-narrowed so the row's mixed-type list elements (integers +
  # NaiveDateTimes) don't trip the compiler's structural-comparison warning.
  defp assert_ttfb_spans_delay(first_byte_us, response_time_us)
       when is_integer(first_byte_us) and is_integer(response_time_us) do
    assert first_byte_us >= @delay_ms * 1_000,
           "TTFB recorded #{first_byte_us}µs for a #{@delay_ms}ms mock"

    assert first_byte_us <= response_time_us,
           "TTFB #{first_byte_us}µs exceeds total response time #{response_time_us}µs"
  end

  test "a delayed mock's exchange reports the time the client actually waited" do
    tenant = create_tenant()

    {:ok, _mock} =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "delayed mock",
        type: :mock,
        enabled: true,
        priority: 100,
        response_delay_ms: @delay_ms,
        conditions: %{
          "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
          "2" => %{
            "type" => "url",
            "pattern" => "http://delay.test:8443/slow",
            "operator" => "equals_without_query",
            "enabled" => true
          }
        },
        status_code: 200,
        response_text_body: ~s({"served":"mock"}),
        response_headers: %{"content-type" => "application/json"}
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)

    {client_sock, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

    started = System.monotonic_time(:millisecond)

    :ok =
      :gen_tcp.send(
        client_sock,
        "GET /slow HTTP/1.1\r\nHost: delay.test:8443\r\nConnection: close\r\n\r\n"
      )

    response = recv_all(client_sock)
    client_waited_ms = System.monotonic_time(:millisecond) - started

    assert response =~ "HTTP/1.1 200"
    assert response =~ ~s({"served":"mock"})

    # The delay is real from the client's side — that part always worked.
    assert client_waited_ms >= @delay_ms,
           "client waited #{client_waited_ms}ms, expected at least #{@delay_ms}ms"

    Task.await(task, 5_000)

    {:ok, response_time_us, first_byte_us, body_received_us, requested_at, responded_at} =
      await_recorded_exchange(tenant.id)

    # A bodyless GET has no upload to time.
    assert body_received_us == nil,
           "bodyless request recorded request_body_received_us=#{inspect(body_received_us)}"

    # The recorded duration must reflect that wait, not the sub-millisecond
    # tail after the sleep. This is the assertion that failed before the fix.
    assert response_time_us >= @delay_ms * 1_000,
           "exchange recorded #{response_time_us}µs for a #{@delay_ms}ms mock"

    # Time to first byte is anchored at the same backdated start, so a
    # delayed mock's TTFB includes the delay too: the client saw nothing
    # until the sleep elapsed. It can never exceed the total.
    assert is_integer(first_byte_us),
           "exchange recorded no first_byte_response_time_us"

    assert_ttfb_spans_delay(first_byte_us, response_time_us)

    # ...and the row must span it too: requested_at was previously stamped
    # AFTER the sleep, so the exchange claimed a ~1ms life.
    # The columns are `timestamp without time zone`, so these come back naive.
    span_us = NaiveDateTime.diff(responded_at, requested_at, :microsecond)

    assert span_us >= @delay_ms * 1_000,
           "exchange spanned #{span_us}µs, so requested_at was stamped after the delay"
  end
end
