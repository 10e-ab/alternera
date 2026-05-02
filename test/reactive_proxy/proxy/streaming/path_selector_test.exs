defmodule ReactiveProxy.Proxy.Streaming.PathSelectorTest do
  @moduledoc """
  Contract tests for ReactiveProxy.Proxy.Streaming.PathSelector.

  See specs/023-streaming-proxy/contracts/path-selector.md and FR-030.

  These tests are written before the module is implemented (TDD red phase) —
  they will fail to compile until ReactiveProxy.Proxy.Streaming.PathSelector
  exists. That is intentional.
  """

  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.PathSelector

  @telemetry_event [:reactive_proxy, :path_selector, :decision]

  # Default args representing a tenant with no body-touching configuration,
  # streaming permitted across all protocols.
  defp base_args(overrides \\ %{}) do
    defaults = %{
      tenant_id: "tenant-#{System.unique_integer([:positive])}",
      tenant_flags: %{
        force_parse_reserialize: false,
        body_mutation_required: false,
        body_inspection_required: false,
        body_inspect_max_bytes: 1_048_576
      },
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
        send(test_pid, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  describe "decide/1 → :legacy reasons (priority order)" do
    test "force_parse_reserialize=true returns {:legacy, :force_parse_reserialize_set} (highest priority)" do
      args =
        base_args(%{
          tenant_flags: %{
            force_parse_reserialize: true,
            # Even with both other flags set, force takes priority.
            body_mutation_required: true,
            body_inspection_required: true,
            body_inspect_max_bytes: 1_048_576
          }
        })

      assert {:legacy, :force_parse_reserialize_set} = PathSelector.decide(args)
    end

    test "body_mutation_required=true (force=false) returns {:legacy, :body_mutation_required}" do
      args =
        base_args(%{
          tenant_flags: %{
            force_parse_reserialize: false,
            body_mutation_required: true,
            body_inspection_required: false,
            body_inspect_max_bytes: 1_048_576
          }
        })

      assert {:legacy, :body_mutation_required} = PathSelector.decide(args)
    end

    test "inbound_protocol=:h2c_upgrade returns {:legacy, :h2c_upgrade_deferred}" do
      args = base_args(%{inbound_protocol: :h2c_upgrade})

      assert {:legacy, :h2c_upgrade_deferred} = PathSelector.decide(args)
    end

    test "inbound HTTP/2 with allowed_outbound_protocols=[:http1] returns {:legacy, :protocol_mismatch}" do
      args =
        base_args(%{
          inbound_protocol: :http2,
          transport: :tls,
          allowed_outbound_protocols: [:http1]
        })

      assert {:legacy, :protocol_mismatch} = PathSelector.decide(args)
    end
  end

  describe "decide/1 → :streaming happy paths" do
    test "http1 over tcp, no body inspection → :h1 codec, :skip buffer" do
      args = base_args()

      assert {:streaming, decision} = PathSelector.decide(args)
      assert decision.codec == :h1
      assert decision.inspection_buffer == :skip
      assert decision.inspection_cap_bytes == nil
      assert decision.transport == :tcp
    end

    test "http1 over tls with body_inspection_required=true allocates buffer with cap" do
      args =
        base_args(%{
          transport: :tls,
          tenant_flags: %{
            force_parse_reserialize: false,
            body_mutation_required: false,
            body_inspection_required: true,
            body_inspect_max_bytes: 2_097_152
          }
        })

      assert {:streaming, decision} = PathSelector.decide(args)
      assert decision.codec == :h1
      assert decision.inspection_buffer == :allocate
      assert decision.inspection_cap_bytes == 2_097_152
      assert decision.transport == :tls
    end

    test "http2 over tls → :h2 codec" do
      args = base_args(%{inbound_protocol: :http2, transport: :tls})

      assert {:streaming, decision} = PathSelector.decide(args)
      assert decision.codec == :h2
      assert decision.transport == :tls
      assert decision.inspection_buffer == :skip
    end

    test "websocket_upgrade → :ws_relay codec" do
      args = base_args(%{inbound_protocol: :websocket_upgrade})

      assert {:streaming, decision} = PathSelector.decide(args)
      assert decision.codec == :ws_relay
    end
  end

  describe "telemetry: [:reactive_proxy, :path_selector, :decision]" do
    test "fires once on a :legacy decision with reason metadata" do
      attach_telemetry("path-selector-test-legacy-#{System.unique_integer([:positive])}")

      args =
        base_args(%{
          tenant_flags: %{
            force_parse_reserialize: true,
            body_mutation_required: false,
            body_inspection_required: false,
            body_inspect_max_bytes: 1_048_576
          }
        })

      _ = PathSelector.decide(args)

      assert_receive {:telemetry, @telemetry_event, _measurements, metadata}, 200
      assert metadata.tenant_id == args.tenant_id
      assert metadata.decision == :legacy
      assert metadata.reason == :force_parse_reserialize_set
      # On legacy decisions codec/inspection_buffer may be nil
      assert Map.has_key?(metadata, :codec)
      assert Map.has_key?(metadata, :entry_point)
      assert Map.has_key?(metadata, :inspection_buffer)

      # Should fire exactly once.
      refute_receive {:telemetry, @telemetry_event, _, _}, 50
    end

    test "fires once on a :streaming decision with codec metadata" do
      attach_telemetry("path-selector-test-streaming-#{System.unique_integer([:positive])}")

      args =
        base_args(%{
          inbound_protocol: :http2,
          transport: :tls,
          tenant_flags: %{
            force_parse_reserialize: false,
            body_mutation_required: false,
            body_inspection_required: true,
            body_inspect_max_bytes: 1_048_576
          }
        })

      _ = PathSelector.decide(args)

      assert_receive {:telemetry, @telemetry_event, _measurements, metadata}, 200
      assert metadata.tenant_id == args.tenant_id
      assert metadata.decision == :streaming
      assert metadata.codec == :h2
      assert metadata.inspection_buffer == :allocate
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
          transport: :tls,
          tenant_flags: %{
            force_parse_reserialize: false,
            body_mutation_required: false,
            body_inspection_required: true,
            body_inspect_max_bytes: 4096
          }
        })

      assert PathSelector.decide(args) == PathSelector.decide(args)
    end

    test "legacy reason is stable across repeated calls" do
      args = base_args(%{inbound_protocol: :h2c_upgrade})

      assert PathSelector.decide(args) == PathSelector.decide(args)
    end
  end
end
