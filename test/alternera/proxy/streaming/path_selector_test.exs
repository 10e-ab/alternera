defmodule Alternera.Proxy.Streaming.PathSelectorTest do
  @moduledoc """
  Contract tests for Alternera.Proxy.Streaming.PathSelector.

  See specs/023-streaming-proxy/contracts/path-selector.md and FR-030.

  These tests are written before the module is implemented (TDD red phase) —
  they will fail to compile until Alternera.Proxy.Streaming.PathSelector
  exists. That is intentional.
  """

  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.PathSelector

  @telemetry_event [:alternera, :path_selector, :decision]

  # Default args: streaming permitted across all protocols.
  defp base_args(overrides \\ %{}) do
    defaults = %{
      tenant_id: "tenant-#{System.unique_integer([:positive])}",
      allowed_outbound_protocols: [:http1, :https1, :http2, :https2],
      inbound_protocol: :http1,
      transport: :tcp
    }

    Map.merge(defaults, overrides)
  end

  defp attach_telemetry(handler_id) do
    test_pid = self()

    :telemetry.attach(
      handler_id,
      @telemetry_event,
      fn event, measurements, metadata, _config ->
        # The handler runs in the process that decided: another async
        # test's decisions are not this one's.
        if self() == test_pid, do: send(test_pid, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  describe "decide/1 → :refuse reasons (priority order)" do
    test "inbound_protocol=:h2c_upgrade returns {:refuse, :h2c_upgrade_deferred}" do
      args = base_args(%{inbound_protocol: :h2c_upgrade})

      assert {:refuse, :h2c_upgrade_deferred} = PathSelector.decide(args)
    end

    test "inbound HTTP/2 with allowed_outbound_protocols=[:http1] now streams (H2->H1 bridge)" do
      # Feature 024: H2-in / H1-out is no longer a legacy :protocol_mismatch —
      # the H2 holder codec transparently bridges it to the H1 pool, so
      # PathSelector returns a :streaming decision on the :h2 codec.
      args =
        base_args(%{
          inbound_protocol: :http2,
          transport: :tls,
          allowed_outbound_protocols: [:http1]
        })

      assert {:streaming, decision} = PathSelector.decide(args)
      assert decision.codec == :h2
      assert decision.transport == :tls
    end
  end

  describe "decide/1 → :streaming happy paths" do
    test "http1 over tcp → :h1 codec" do
      args = base_args()

      assert {:streaming, decision} = PathSelector.decide(args)
      assert decision == %{codec: :h1, transport: :tcp}
    end

    test "http1 over tls → :h1 codec" do
      args = base_args(%{transport: :tls})

      assert {:streaming, decision} = PathSelector.decide(args)
      assert decision == %{codec: :h1, transport: :tls}
    end

    test "http2 over tls → :h2 codec" do
      args = base_args(%{inbound_protocol: :http2, transport: :tls})

      assert {:streaming, decision} = PathSelector.decide(args)
      assert decision.codec == :h2
      assert decision.transport == :tls
    end

    test "websocket_upgrade → :ws_relay codec" do
      args = base_args(%{inbound_protocol: :websocket_upgrade})

      assert {:streaming, decision} = PathSelector.decide(args)
      assert decision.codec == :ws_relay
    end
  end

  describe "telemetry: [:alternera, :path_selector, :decision]" do
    test "fires once on a :refuse decision with reason metadata" do
      attach_telemetry("path-selector-test-refuse-#{System.unique_integer([:positive])}")

      args = base_args(%{inbound_protocol: :h2c_upgrade})

      _ = PathSelector.decide(args)

      assert_receive {:telemetry, @telemetry_event, _measurements, metadata}, 200
      assert metadata.tenant_id == args.tenant_id
      assert metadata.decision == :refuse
      assert metadata.reason == :h2c_upgrade_deferred
      assert metadata.codec == nil
      assert Map.has_key?(metadata, :entry_point)

      # Should fire exactly once.
      refute_receive {:telemetry, @telemetry_event, _, _}, 50
    end

    test "fires once on a :streaming decision with codec metadata" do
      attach_telemetry("path-selector-test-streaming-#{System.unique_integer([:positive])}")

      args =
        base_args(%{
          inbound_protocol: :http2,
          transport: :tls
        })

      _ = PathSelector.decide(args)

      assert_receive {:telemetry, @telemetry_event, _measurements, metadata}, 200
      assert metadata.tenant_id == args.tenant_id
      assert metadata.decision == :streaming
      assert metadata.codec == :h2
      assert Map.has_key?(metadata, :entry_point)
      assert Map.has_key?(metadata, :reason)

      refute_receive {:telemetry, @telemetry_event, _, _}, 50
    end
  end

  describe "purity" do
    test "same inputs always produce the same output" do
      args =
        base_args(%{
          inbound_protocol: :http2,
          transport: :tls
        })

      assert PathSelector.decide(args) == PathSelector.decide(args)
    end

    test "the refusal reason is stable across repeated calls" do
      args = base_args(%{inbound_protocol: :h2c_upgrade})

      assert PathSelector.decide(args) == PathSelector.decide(args)
    end
  end
end
