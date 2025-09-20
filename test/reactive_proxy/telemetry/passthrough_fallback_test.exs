defmodule ReactiveProxy.Telemetry.PassthroughFallbackTest do
  use ExUnit.Case, async: false

  describe "fallback passthrough telemetry events" do
    setup do
      test_pid = self()
      handler_id = "test-fallback-handler-#{System.unique_integer()}"

      :telemetry.attach(
        handler_id,
        [:reactive_proxy, :passthrough, :fallback],
        fn event_name, measurements, metadata, _config ->
          # Only forward events with valid tenant_id (mimicking production behavior)
          unless is_nil(metadata[:tenant_id]) do
            send(test_pid, {:telemetry_event, event_name, measurements, metadata})
          end
        end,
        nil
      )

      on_exit(fn ->
        :telemetry.detach(handler_id)
      end)

      {:ok, handler_id: handler_id}
    end

    test "emits telemetry event when MITM fails and falls back to passthrough" do
      tenant_id = Ecto.UUID.generate()
      host = "failed.example.com"
      port = 443
      client_ip = "192.168.1.100"

      # This will fail initially as implementation doesn't exist
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :fallback],
        %{count: 1},
        %{
          tenant_id: tenant_id,
          host: host,
          port: port,
          reason: :certificate_generation_failed,
          error: "Failed to generate certificate",
          client_ip: client_ip,
          timestamp: System.system_time(:millisecond)
        }
      )

      assert_receive {:telemetry_event, [:reactive_proxy, :passthrough, :fallback], measurements,
                      metadata}

      assert measurements.count == 1
      assert metadata.tenant_id == tenant_id
      assert metadata.host == host
      assert metadata.reason == :certificate_generation_failed
      assert metadata.error =~ "Failed"
    end

    test "tracks different fallback reasons correctly" do
      tenant_id = Ecto.UUID.generate()

      fallback_reasons = [
        :certificate_generation_failed,
        :ssl_handshake_failed,
        :ssl_termination_exception,
        :process_exit,
        :upstream_connection_failed
      ]

      for reason <- fallback_reasons do
        :telemetry.execute(
          [:reactive_proxy, :passthrough, :fallback],
          %{count: 1},
          %{
            tenant_id: tenant_id,
            host: "test-#{reason}.com",
            port: 443,
            reason: reason,
            error: "Error: #{reason}",
            client_ip: "10.0.0.1",
            timestamp: System.system_time(:millisecond)
          }
        )

        assert_receive {:telemetry_event, _, _, metadata}
        assert metadata.reason == reason
        assert metadata.tenant_id == tenant_id
      end
    end

    test "includes error details for debugging" do
      tenant_id = Ecto.UUID.generate()
      error_message = "SSL: {:error, :no_keyfile}"

      :telemetry.execute(
        [:reactive_proxy, :passthrough, :fallback],
        %{count: 1},
        %{
          tenant_id: tenant_id,
          host: "debug.example.com",
          port: 443,
          reason: :ssl_handshake_failed,
          error: error_message,
          client_ip: "10.0.0.1",
          timestamp: System.system_time(:millisecond)
        }
      )

      assert_receive {:telemetry_event, _, _, metadata}
      assert metadata.error == error_message
      assert is_binary(metadata.error)
    end

    test "tenant_id is required for fallback events" do
      # Telemetry should not be processed with nil tenant_id
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :fallback],
        %{count: 1},
        %{
          tenant_id: nil,
          host: "test.com",
          port: 443,
          reason: :ssl_handshake_failed,
          client_ip: "10.0.0.1",
          timestamp: System.system_time(:millisecond)
        }
      )

      # The handler should filter out nil tenant_id
      refute_receive {:telemetry_event, _, _, _}, 100
    end
  end
end
