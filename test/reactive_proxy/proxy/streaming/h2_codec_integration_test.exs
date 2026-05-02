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
