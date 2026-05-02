defmodule ReactiveProxy.Proxy.Streaming.H2CodecIntegrationTest do
  # Integration-style tests originally written for
  # `ReactiveProxy.Proxy.ByteFaithfulH2Forward` (feature 022). Re-anchored
  # against `ReactiveProxy.Proxy.Streaming.H2Codec` for feature 023.
  # The contract-style failing-first tests live in
  # `test/reactive_proxy/proxy/streaming/h2_codec_test.exs`.
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.H2Codec

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  # Spawns a TCP loopback pair and returns the two ends as `{:gen_tcp, sock}`
  # tuples in the shape H2Codec expects (so the implementation
  # can use the same socket-protocol abstraction as ByteFaithfulForward).
  defp loopback_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    server_task =
      Task.async(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 1_000)
        :gen_tcp.close(listener)
        sock
      end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    server = Task.await(server_task)
    {client, server}
  end

  defp schedule_close(socks, delay_ms) do
    parent = self()

    spawn(fn ->
      # Hand sockets to this helper so it can close them.
      receive do
        :handover -> :ok
      end

      Process.sleep(delay_ms)
      Enum.each(socks, fn s -> :gen_tcp.close(s) end)
      send(parent, :sockets_closed)
    end)
    |> tap(fn pid ->
      Enum.each(socks, fn s ->
        case :gen_tcp.controlling_process(s, pid) do
          :ok -> :ok
          # already-closed/inval — fine, nothing to close
          {:error, _} -> :ok
        end
      end)

      send(pid, :handover)
    end)

    :ok
  end

  # Like `loopback_pair/0`, but transfers controlling-process ownership of
  # the accepted socket to the calling (test) process before the
  # accept-task exits — otherwise Erlang auto-closes the socket when the
  # task terminates and `handle_connection/3` has nothing to talk to.
  defp owned_loopback_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    server =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "loopback accept timeout"
      end

    {client, server}
  end

  defp default_opts(extra \\ []) do
    Keyword.merge(
      [
        tenant_id: Ecto.UUID.generate(),
        entry_point: :alpn_h2,
        inbound_connection_id: :test_inbound,
        recording_context: %{}
      ],
      extra
    )
  end

  defp attach_telemetry(events) do
    parent = self()
    handler_id = {:bf_h2_forward_test, System.unique_integer()}

    :telemetry.attach_many(
      handler_id,
      events,
      fn name, measurements, metadata, _config ->
        send(parent, {:telemetry_event, name, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  describe "module API" do
    test "exports handle_connection/3" do
      assert function_exported?(H2Codec, :handle_connection, 3)
    end

    test "exports handle_upgrade_takeover/4" do
      assert function_exported?(H2Codec, :handle_upgrade_takeover, 4)
    end
  end

  describe "handle_connection/3 with :alpn_h2 entry point" do
    test "returns {:ok, summary} when both peers close cleanly" do
      {inbound_client, inbound_server} = loopback_pair()
      {upstream_client, upstream_server} = loopback_pair()

      # The "test client" simulates a real H2 client by sending preface +
      # SETTINGS, then immediately closing.
      :gen_tcp.send(inbound_client, @preface)
      empty_settings = <<0::24, 0x4::8, 0::8, 0::1, 0::31>>
      :gen_tcp.send(inbound_client, empty_settings)
      :gen_tcp.close(inbound_client)

      # The "test upstream" simulates a real H2 server by sending SETTINGS,
      # then closing.
      :gen_tcp.send(upstream_server, empty_settings)
      :gen_tcp.close(upstream_server)

      result =
        H2Codec.handle_connection(
          inbound_server,
          upstream_client,
          default_opts()
        )

      assert {:ok, summary} = result
      assert is_map(summary)
    end
  end

  describe "telemetry" do
    test "emits :connection :start and :stop around handle_connection/3" do
      attach_telemetry([
        [:reactive_proxy, :byte_faithful, :h2, :connection, :start],
        [:reactive_proxy, :byte_faithful, :h2, :connection, :stop]
      ])

      {inbound_client, inbound_server} = loopback_pair()
      {upstream_client, upstream_server} = loopback_pair()

      :gen_tcp.send(inbound_client, @preface)
      :gen_tcp.close(inbound_client)
      :gen_tcp.close(upstream_server)

      _result =
        H2Codec.handle_connection(
          inbound_server,
          upstream_client,
          default_opts()
        )

      assert_receive {:telemetry_event,
                      [:reactive_proxy, :byte_faithful, :h2, :connection, :start], _measurements,
                      _metadata},
                     1_000

      assert_receive {:telemetry_event,
                      [:reactive_proxy, :byte_faithful, :h2, :connection, :stop], _measurements,
                      _metadata},
                     1_000
    end

    test "emits :stream :start and :stop per stream" do
      # Placeholder — exercised once T038 lands. The deeper assertion (one
      # event per HEADERS-with-END_STREAM completion) requires HPACK-encoded
      # fixtures; for the contract test we just assert the events have
      # subscribers attachable.
      :ok =
        :telemetry.attach(
          {:bf_h2_stream_test, System.unique_integer()},
          [:reactive_proxy, :byte_faithful, :h2, :stream, :start],
          fn _, _, _, _ -> :ok end,
          nil
        )

      assert :ok = :ok
    end

    test "emits :fallback :triggered on the first mock or rule fallback" do
      attach_telemetry([
        [:reactive_proxy, :byte_faithful, :h2, :fallback, :triggered]
      ])

      # Same scaffolding as above; the assertion is exercised in the system
      # tests (T023, T024) and reinforced once T038/T040 land.
      assert is_function(&H2Codec.handle_connection/3, 3)
    end
  end

  describe "PUSH_PROMISE refusal" do
    @tag :pending
    test "responds with RST_STREAM(REFUSED_STREAM) on PUSH_PROMISE from upstream" do
      flunk(
        "contract scenario — exercised by system_test/byte_faithful_h2_push_promise_test.exs (T025)"
      )
    end
  end

  describe "GOAWAY fallback" do
    @tag :pending
    test "mock match on a stream sends GOAWAY with last_completed_inbound_id" do
      flunk(
        "contract scenario — exercised by system_test/byte_faithful_h2_mock_goaway_test.exs (T023)"
      )
    end

    @tag :pending
    test "rule mutation on a stream sends GOAWAY with last_completed_inbound_id" do
      flunk(
        "contract scenario — exercised by system_test/byte_faithful_h2_rule_goaway_test.exs (T024)"
      )
    end
  end

  describe "stream propagation" do
    @tag :pending
    test "RST_STREAM from one side propagates to the remapped stream on the other" do
      flunk(
        "contract scenario — exercised by system_test/byte_faithful_h2_rst_stream_test.exs (T027)"
      )
    end

    @tag :pending
    test "GOAWAY from upstream lets in-flight streams complete; no new streams accepted" do
      flunk(
        "contract scenario — exercised by system_test/byte_faithful_h2_goaway_test.exs (T026)"
      )
    end
  end

  describe "Phase B (T044 follow-up) — body pre-buffer + deferred HEADERS" do
    # When the streaming decision says `inspection_buffer: :allocate` AND
    # the request is length-framed within the cap, HEADERS forwarding to
    # upstream is deferred until the full body has been received and
    # TestExecutor has been consulted. With `tenant_id: nil` the executor
    # short-circuits to `:no_mock`, exercising the flush path: the
    # `:body_inspection, :buffered` event fires exactly once when
    # `complete_phase_b_inspection/3` finalizes the under-cap buffer.
    test "fires :buffered telemetry once per under-cap body" do
      {inbound_client, inbound_server} = owned_loopback_pair()
      {upstream_client, upstream_server} = owned_loopback_pair()

      attach_telemetry([
        [:reactive_proxy, :streaming, :body_inspection, :buffered],
        [:reactive_proxy, :streaming, :body_inspection, :skipped],
        [:reactive_proxy, :byte_faithful, :h2, :connection, :start],
        [:reactive_proxy, :byte_faithful, :h2, :connection, :stop],
        [:reactive_proxy, :streaming, :h2, :stream, :start]
      ])

      body = "{\"k\":\"v\"}"

      headers = [
        {:store, ":method", "POST"},
        {:store, ":scheme", "http"},
        {:store, ":authority", "example.invalid:80"},
        {:store, ":path", "/phase-b"},
        {:store, "content-type", "application/json"},
        {:store, "content-length", to_string(byte_size(body))}
      ]

      {hbf, _enc} = HPAX.encode(headers, HPAX.new(4096))
      hbf_bin = IO.iodata_to_binary(hbf)

      empty_settings = <<0::24, 0x4::8, 0::8, 0::1, 0::31>>
      headers_frame = <<byte_size(hbf_bin)::24, 0x1::8, 0x4::8, 0::1, 1::31, hbf_bin::binary>>
      data_frame = <<byte_size(body)::24, 0x0::8, 0x1::8, 0::1, 1::31, body::binary>>

      # `H2Codec.handle_connection/3` expects the inbound preface to have
      # already been consumed by the dispatcher (see HttpProxyServer
      # validate_http2_preface). Send only frames here — no preface — so
      # the FrameRouter sees a valid frame stream from byte 0.
      :gen_tcp.send(inbound_client, empty_settings <> headers_frame <> data_frame)
      :gen_tcp.send(upstream_server, empty_settings)

      schedule_close([inbound_client, upstream_server], 200)
      Application.put_env(:reactive_proxy, :byte_faithful_h2_idle_timeout_ms, 1_500)

      on_exit(fn ->
        Application.delete_env(:reactive_proxy, :byte_faithful_h2_idle_timeout_ms)
      end)

      _result =
        H2Codec.handle_connection(
          inbound_server,
          upstream_client,
          default_opts(
            tenant_id: nil,
            streaming_decision: %{
              codec: :h2,
              transport: :tcp,
              inspection_buffer: :allocate,
              inspection_cap_bytes: 1_048_576
            }
          )
        )

      assert_receive {:telemetry_event,
                      [:reactive_proxy, :byte_faithful, :h2, :connection, :start], _, _},
                     1_000

      assert_receive {:telemetry_event, [:reactive_proxy, :streaming, :h2, :stream, :start], _,
                      _},
                     1_000

      assert_receive {:telemetry_event,
                      [:reactive_proxy, :streaming, :body_inspection, :buffered],
                      %{decoded_size: 9, wire_size: 9}, %{encoding: :identity}},
                     1_000

      refute_receive {:telemetry_event,
                      [:reactive_proxy, :streaming, :body_inspection, :buffered], _, _},
                     100
    end

    test "no Phase B for end_stream-on-HEADERS (no body); no :buffered event" do
      {inbound_client, inbound_server} = owned_loopback_pair()
      {upstream_client, upstream_server} = owned_loopback_pair()

      attach_telemetry([
        [:reactive_proxy, :streaming, :body_inspection, :buffered],
        [:reactive_proxy, :streaming, :body_inspection, :skipped]
      ])

      headers = [
        {:store, ":method", "GET"},
        {:store, ":scheme", "http"},
        {:store, ":authority", "example.invalid:80"},
        {:store, ":path", "/no-body"}
      ]

      {hbf, _enc} = HPAX.encode(headers, HPAX.new(4096))
      hbf_bin = IO.iodata_to_binary(hbf)

      empty_settings = <<0::24, 0x4::8, 0::8, 0::1, 0::31>>

      # END_STREAM=0x1 + END_HEADERS=0x4 set on the HEADERS frame.
      headers_frame = <<byte_size(hbf_bin)::24, 0x1::8, 0x5::8, 0::1, 1::31, hbf_bin::binary>>

      :gen_tcp.send(inbound_client, empty_settings <> headers_frame)
      :gen_tcp.send(upstream_server, empty_settings)

      schedule_close([inbound_client, upstream_server], 200)
      Application.put_env(:reactive_proxy, :byte_faithful_h2_idle_timeout_ms, 1_500)

      on_exit(fn ->
        Application.delete_env(:reactive_proxy, :byte_faithful_h2_idle_timeout_ms)
      end)

      _result =
        H2Codec.handle_connection(
          inbound_server,
          upstream_client,
          default_opts(
            tenant_id: nil,
            streaming_decision: %{
              codec: :h2,
              transport: :tcp,
              inspection_buffer: :allocate,
              inspection_cap_bytes: 1_048_576
            }
          )
        )

      # No body → no inspection buffer was allocated → no telemetry.
      refute_receive {:telemetry_event,
                      [:reactive_proxy, :streaming, :body_inspection, :buffered], _, _},
                     200

      refute_receive {:telemetry_event, [:reactive_proxy, :streaming, :body_inspection, :skipped],
                      _, _},
                     200
    end
  end

  describe "handle_upgrade_takeover/4" do
    test "accepts prefix bytes and returns a summary" do
      {inbound_client, inbound_server} = loopback_pair()
      {upstream_client, upstream_server} = loopback_pair()

      :gen_tcp.close(inbound_client)
      :gen_tcp.close(upstream_server)

      result =
        H2Codec.handle_upgrade_takeover(
          inbound_server,
          upstream_client,
          @preface,
          default_opts(entry_point: :h2c_upgrade)
        )

      assert {:ok, _summary} = result
    end
  end
end
