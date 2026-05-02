defmodule ReactiveProxy.Proxy.Streaming.StreamBudgetAdmissionTest do
  @moduledoc """
  TDD Phase 3.2 (T029a) — failing-first tests for StreamBudget admission
  on the streaming H2 codec.

  Spec: FR-016a in `specs/023-streaming-proxy/spec.md`
  ADR:  `docs/ADR-byte-faithful-h2-admission.md`

  Module under test: `ReactiveProxy.Proxy.Streaming.H2Codec` (and its
  per-stream state, which carries a `claimed?` boolean per FR-016a).

  The streaming H2 codec MUST:

  1. Call `ReactiveProxy.Proxy.StreamBudget.claim_stream(tenant_id)` when
     a new inbound HEADERS frame opens a stream, BEFORE allocating an
     outbound stream id.

  2. On `{:error, :budget_exhausted}`, emit `RST_STREAM(REFUSED_STREAM=0x7)`
     to the inbound peer for that stream id, NOT allocate an outbound
     stream id, NOT increment streams_total, NOT start a StreamRec.

  3. Call `StreamBudget.release_stream(tenant_id)` exactly once per claim:
       * normal end-stream
       * RST received from either side
       * RST sent on legacy fallback
       * synthetic mock-fired stream completion

  4. On connection teardown (idle timeout, :tcp_closed, :ssl_closed,
     try-catch exit) sweep claimed-but-unreleased streams.

  5. Synthetic mock streams ALSO go through claim/release.

  6. Emit telemetry `[:reactive_proxy, :streaming, :h2, :stream, :refused]`
     on :budget_exhausted with metadata tenant_id, inbound_stream_id,
     reason :budget_exhausted.

  Tests fail-to-compile until T043a (admission integration) lands.
  """
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.H2Codec
  alias ReactiveProxy.Proxy.StreamBudget

  import Bitwise

  # RFC 7540 frame types
  @data 0x0
  @headers 0x1
  @rst_stream 0x3
  @settings 0x4

  # Flags
  @flag_end_stream 0x1
  @flag_end_headers 0x4

  # RFC 7540 §7 error codes
  @refused_stream 0x7

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  defp frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  defp hpack_encode(headers) do
    {block, _t} = HPAX.encode(headers, HPAX.new(4096))
    IO.iodata_to_binary(block)
  end

  defp default_request_headers do
    [
      {":method", "GET"},
      {":scheme", "https"},
      {":authority", "example.com"},
      {":path", "/"}
    ]
  end

  defp default_opts(extra \\ []) do
    Keyword.merge(
      [
        tenant_id: Ecto.UUID.generate(),
        entry_point: :alpn_h2,
        outbound_max_frame_size: 16_384
      ],
      extra
    )
  end

  defp emitted_frames(out) when is_binary(out), do: parse_frames(out)
  defp emitted_frames(out) when is_list(out), do: List.flatten(Enum.map(out, &emitted_frames/1))

  defp emitted_frames({:frame, type, flags, stream_id, payload}),
    do: [{type, flags, stream_id, payload}]

  defp emitted_frames({:bytes, bin}), do: parse_frames(bin)

  defp parse_frames(<<>>), do: []

  defp parse_frames(<<length::24, type::8, flags::8, _r::1, stream_id::31, rest::binary>>) do
    <<payload::binary-size(length), tail::binary>> = rest
    [{type, flags, stream_id, payload} | parse_frames(tail)]
  end

  defp attach_telemetry(events) do
    parent = self()
    handler_id = {:admission_test, System.unique_integer()}

    :telemetry.attach_many(
      handler_id,
      events,
      fn name, m, md, _ -> send(parent, {:telemetry_event, name, m, md}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  describe "claim succeeds — stream allocated, claimed? true" do
    test "first inbound stream claims and allocates" do
      tenant_id = Ecto.UUID.generate()
      state = H2Codec.new(default_opts(tenant_id: tenant_id))

      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      block = hpack_encode(default_request_headers())
      flags = @flag_end_headers ||| @flag_end_stream
      {:ok, _out, state} = H2Codec.feed_inbound(state, frame(@headers, flags, 1, block))

      # The codec MUST expose claimed? on per-stream state so connection
      # teardown can sweep. We accept either an explicit accessor or an
      # introspection function.
      assert H2Codec.stream_claimed?(state, 1) == true
    end
  end

  describe "claim returns :budget_exhausted — RST_STREAM(REFUSED_STREAM)" do
    test "no outbound stream id allocated; RST emitted to inbound; no streams_total increment" do
      tenant_id = Ecto.UUID.generate()
      attach_telemetry([[:reactive_proxy, :streaming, :h2, :stream, :refused]])

      # Simulate budget exhaustion via an injected hook OR by configuring
      # the StreamBudget for this tenant to a 0 budget. The codec's API
      # MUST allow injecting a budget verdict for testability.
      state =
        H2Codec.new(
          default_opts(
            tenant_id: tenant_id,
            stream_budget: fn ^tenant_id -> {:error, :budget_exhausted} end
          )
        )

      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      block = hpack_encode(default_request_headers())
      flags = @flag_end_headers ||| @flag_end_stream
      {:ok, out, _state} = H2Codec.feed_inbound(state, frame(@headers, flags, 1, block))

      frames = emitted_frames(out)

      assert Enum.any?(frames, fn
               {@rst_stream, _f, 1, <<@refused_stream::32>>} -> true
               _ -> false
             end),
             "expected RST_STREAM(REFUSED_STREAM) for stream 1; got: #{inspect(frames)}"

      # No outbound HEADERS for this stream (no upstream allocation).
      refute Enum.any?(frames, fn
               {@headers, _, _, _} -> true
               _ -> false
             end),
             "no HEADERS toward upstream when budget exhausted"

      assert_receive {:telemetry_event, [:reactive_proxy, :streaming, :h2, :stream, :refused],
                      _measurements, md},
                     1_000

      assert md[:tenant_id] == tenant_id
      assert md[:inbound_stream_id] == 1
      assert md[:reason] == :budget_exhausted
    end
  end

  describe "release_stream called exactly once per claim" do
    test "normal end-stream releases" do
      tenant_id = Ecto.UUID.generate()
      state = H2Codec.new(default_opts(tenant_id: tenant_id))

      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      block = hpack_encode(default_request_headers())
      flags = @flag_end_headers ||| @flag_end_stream
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@headers, flags, 1, block))

      assert H2Codec.stream_claimed?(state, 1) == true

      # Simulate response END_STREAM from upstream — the codec must release.
      response = hpack_encode([{":status", "200"}])
      response_flags = @flag_end_headers ||| @flag_end_stream
      {:ok, _, state} = H2Codec.feed_outbound(state, frame(@headers, response_flags, 1, response))

      assert H2Codec.stream_claimed?(state, 1) == false,
             "release_stream MUST be called exactly once on normal end-stream"
    end

    test "RST received from inbound side releases" do
      tenant_id = Ecto.UUID.generate()
      state = H2Codec.new(default_opts(tenant_id: tenant_id))

      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      block = hpack_encode(default_request_headers())
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@headers, @flag_end_headers, 1, block))

      assert H2Codec.stream_claimed?(state, 1) == true

      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@rst_stream, 0, 1, <<0x8::32>>))

      assert H2Codec.stream_claimed?(state, 1) == false
    end

    test "RST received from outbound side releases" do
      tenant_id = Ecto.UUID.generate()
      state = H2Codec.new(default_opts(tenant_id: tenant_id))

      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      block = hpack_encode(default_request_headers())
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@headers, @flag_end_headers, 1, block))

      {:ok, _, state} = H2Codec.feed_outbound(state, frame(@rst_stream, 0, 1, <<0x8::32>>))

      assert H2Codec.stream_claimed?(state, 1) == false
    end

    test "RST sent on legacy fallback releases" do
      # When the codec falls back to parse-and-reserialize and emits a RST,
      # the claim must be released exactly once.
      tenant_id = Ecto.UUID.generate()
      state = H2Codec.new(default_opts(tenant_id: tenant_id))

      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      block = hpack_encode(default_request_headers())
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@headers, @flag_end_headers, 1, block))

      assert H2Codec.stream_claimed?(state, 1) == true

      {:ok, state} = H2Codec.fallback_legacy(state, 1)

      assert H2Codec.stream_claimed?(state, 1) == false
    end

    test "synthetic mock-fired stream completion releases" do
      tenant_id = Ecto.UUID.generate()
      mock_response = [{":status", "418"}]

      state = H2Codec.new(default_opts(tenant_id: tenant_id))

      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      block = hpack_encode(default_request_headers())
      flags = @flag_end_headers ||| @flag_end_stream
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@headers, flags, 1, block))

      assert H2Codec.stream_claimed?(state, 1) == true

      {:ok, _, state} = H2Codec.fire_mock(state, 1, mock_response, "")

      assert H2Codec.stream_claimed?(state, 1) == false
    end
  end

  describe "connection teardown sweep" do
    test "all claimed-but-unreleased streams released on :tcp_closed" do
      tenant_id = Ecto.UUID.generate()
      state = H2Codec.new(default_opts(tenant_id: tenant_id))

      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      block = hpack_encode(default_request_headers())

      # Open three streams.
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@headers, @flag_end_headers, 1, block))
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@headers, @flag_end_headers, 3, block))
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@headers, @flag_end_headers, 5, block))

      assert H2Codec.stream_claimed?(state, 1) == true
      assert H2Codec.stream_claimed?(state, 3) == true
      assert H2Codec.stream_claimed?(state, 5) == true

      {:ok, state} = H2Codec.teardown(state, :tcp_closed)

      refute H2Codec.stream_claimed?(state, 1)
      refute H2Codec.stream_claimed?(state, 3)
      refute H2Codec.stream_claimed?(state, 5)
    end

    test "teardown reasons covered (:tcp_closed, :ssl_closed, :idle_timeout, :crash)" do
      tenant_id = Ecto.UUID.generate()

      for reason <- [:tcp_closed, :ssl_closed, :idle_timeout, :crash] do
        state = H2Codec.new(default_opts(tenant_id: tenant_id))
        {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
        {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

        block = hpack_encode(default_request_headers())

        {:ok, _, state} =
          H2Codec.feed_inbound(state, frame(@headers, @flag_end_headers, 1, block))

        assert H2Codec.stream_claimed?(state, 1) == true

        {:ok, state} = H2Codec.teardown(state, reason)

        refute H2Codec.stream_claimed?(state, 1),
               "stream 1 must be released on teardown reason #{inspect(reason)}"
      end
    end
  end

  describe "synthetic mock streams count toward budget" do
    test "mock-firing claims and releases — flood of mocks cannot bypass admission" do
      tenant_id = Ecto.UUID.generate()
      state = H2Codec.new(default_opts(tenant_id: tenant_id))

      {:ok, _, state} = H2Codec.feed_inbound(state, @preface)
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@settings, 0, 0, <<>>))

      block = hpack_encode(default_request_headers())
      flags = @flag_end_headers ||| @flag_end_stream

      # Three mocked streams: each must claim+release.
      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@headers, flags, 1, block))
      {:ok, _, state} = H2Codec.fire_mock(state, 1, [{":status", "200"}], "ok")
      refute H2Codec.stream_claimed?(state, 1)

      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@headers, flags, 3, block))
      {:ok, _, state} = H2Codec.fire_mock(state, 3, [{":status", "200"}], "ok")
      refute H2Codec.stream_claimed?(state, 3)

      {:ok, _, state} = H2Codec.feed_inbound(state, frame(@headers, flags, 5, block))
      {:ok, _, state} = H2Codec.fire_mock(state, 5, [{":status", "200"}], "ok")
      refute H2Codec.stream_claimed?(state, 5)
    end
  end
end
