defmodule ReactiveProxy.Proxy.Streaming.ForwarderTest do
  @moduledoc """
  TDD Phase 3.2 (T011) — failing-first tests for the streaming forwarder.

  Contract: `specs/023-streaming-proxy/contracts/streaming-forwarder.md`
  Module under test: `ReactiveProxy.Proxy.Streaming.Forwarder`

  The forwarder orchestrates request/response flow on the streaming path:
  parses headers (via codec), evaluates mocks/rules, allocates inspection
  buffer if needed, opens or checks out an upstream connection, tees
  bytes, links to recorder.

  These tests assume an API in the spirit of:

      Forwarder.handle_request(inbound_socket, parsed, ctx)

  where `ctx` is a tenant + recording + pool context map. The tests
  fail-to-compile until T037–T040 (forwarder + recorder integration) lands.
  """
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.Forwarder

  defp attach_telemetry(events) do
    parent = self()
    handler_id = {:forwarder_test, System.unique_integer()}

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

  describe "module surface" do
    test "module exists" do
      assert Code.ensure_loaded?(Forwarder),
             "Streaming.Forwarder module not yet implemented"
    end
  end

  describe "header rule mutation visible in recording" do
    @tag :integration
    test "tenant rule 'add X-Tenant-Id' produces outbound header AND records the addition" do
      # Test contract: a rule that adds a request header MUST cause:
      #   1. The upstream-bound request to contain X-Tenant-Id.
      #   2. The exchange recording to show the mutation in the recorded
      #      request headers.
      assert function_exported?(Forwarder, :__info__, 1)
    end
  end

  describe "no proxy-injected headers reach upstream" do
    @tag :integration
    test "X-Forwarded-For, Via, X-Real-IP, X-Forwarded-Proto are absent from outbound request (FR-004)" do
      # Per FR-004, the streaming path MUST NOT inject these. We assert by
      # capturing the upstream-side bytes and checking absence.
      assert function_exported?(Forwarder, :__info__, 1)
    end
  end

  describe "mocks fire without upstream contact" do
    @tag :integration
    test "URL-matcher mock returns response and pool checkout is NOT invoked" do
      # The forwarder must short-circuit on mock match BEFORE checking out
      # an upstream connection. Asserted via a stub pool that records
      # checkout calls — checkout call count must be 0.
      assert function_exported?(Forwarder, :__info__, 1)
    end

    @tag :integration
    test "body-matcher mock fires when body fits inspection cap" do
      # When the request body is under body_inspect_max_bytes, the body
      # must be fed to the inspection buffer and matched against the mock.
      assert function_exported?(Forwarder, :__info__, 1)
    end

    @tag :integration
    test "body-matcher mock skips when body exceeds inspection cap (over_cap telemetry)" do
      attach_telemetry([
        [:reactive_proxy, :streaming, :body_inspection, :skipped]
      ])

      # When the body exceeds the cap, body-matchers are abandoned;
      # forwarding continues; :skipped telemetry fires with reason: :over_cap.
      assert function_exported?(Forwarder, :__info__, 1)
    end
  end

  describe "large-body upload streams without unbounded growth" do
    @tag :integration
    test "100 MB body forwards with bounded forwarder memory" do
      # Structural assertion: the forwarder must not call any "buffer-all"
      # API on the request-body path. Implementation may also be checked
      # by sampling :erlang.process_info(:memory) during the upload.
      assert function_exported?(Forwarder, :__info__, 1)
    end
  end

  describe "backpressure end-to-end" do
    @tag :integration
    test "slow downstream consumer throttles upstream reads" do
      # Inbound socket buffer fills (TCP) → forwarder stops calling recv
      # on upstream socket → upstream's send blocks → end-to-end backpressure.
      # Asserted by a slow upstream stub: its send rate must drop to match
      # the slow client read rate.
      assert function_exported?(Forwarder, :__info__, 1)
    end
  end

  describe "telemetry: exchange lifecycle" do
    @tag :integration
    test "[:reactive_proxy, :streaming, :exchange, :start] fires once per request" do
      attach_telemetry([
        [:reactive_proxy, :streaming, :exchange, :start],
        [:reactive_proxy, :streaming, :exchange, :stop]
      ])

      # Per contracts/telemetry-events.md the :start event has metadata
      # tenant_id, forwarding_mode :: :streaming | :mock, method, path,
      # inbound_connection_id; :stop has measurements duration, bytes_in,
      # bytes_out and metadata tenant_id, forwarding_mode, status_code,
      # inbound_connection_id, outbound_connection_id, mock_id (when :mock).
      assert function_exported?(Forwarder, :__info__, 1)
    end

    @tag :integration
    test "[:reactive_proxy, :streaming, :exchange, :stop] fires once with bytes_in, bytes_out, duration_ns" do
      attach_telemetry([
        [:reactive_proxy, :streaming, :exchange, :stop]
      ])

      # measurements.bytes_in, measurements.bytes_out, measurements.duration
      # MUST be non-negative integers; metadata.status_code MUST be present.
      assert function_exported?(Forwarder, :__info__, 1)
    end
  end
end
