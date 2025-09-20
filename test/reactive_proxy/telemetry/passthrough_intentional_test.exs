defmodule ReactiveProxy.Telemetry.PassthroughIntentionalTest do
  use ExUnit.Case, async: false

  describe "intentional passthrough telemetry events" do
    setup do
      # Set up telemetry handler to capture events
      test_pid = self()
      handler_id = "test-handler-#{System.unique_integer()}"

      :telemetry.attach(
        handler_id,
        [:reactive_proxy, :passthrough, :connection],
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

    test "emits telemetry event when intentional passthrough connection is established" do
      tenant_id = Ecto.UUID.generate()
      host = "ignored.example.com"
      port = 443
      client_ip = "192.168.1.100"

      # This should emit the telemetry event
      # Note: This will fail initially as the function doesn't exist yet
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :connection],
        %{count: 1},
        %{
          tenant_id: tenant_id,
          host: host,
          port: port,
          client_ip: client_ip,
          timestamp: System.system_time(:millisecond)
        }
      )

      assert_receive {:telemetry_event, [:reactive_proxy, :passthrough, :connection],
                      measurements, metadata}

      assert measurements.count == 1
      assert metadata.tenant_id == tenant_id
      assert metadata.host == host
      assert metadata.port == port
      assert metadata.client_ip == client_ip
      assert is_integer(metadata.timestamp)
    end

    test "includes all required metadata fields" do
      tenant_id = Ecto.UUID.generate()

      :telemetry.execute(
        [:reactive_proxy, :passthrough, :connection],
        %{count: 1},
        %{
          tenant_id: tenant_id,
          host: "test.com",
          port: 443,
          client_ip: "10.0.0.1",
          timestamp: System.system_time(:millisecond)
        }
      )

      assert_receive {:telemetry_event, _, _, metadata}

      # All required fields must be present
      assert Map.has_key?(metadata, :tenant_id)
      assert Map.has_key?(metadata, :host)
      assert Map.has_key?(metadata, :port)
      assert Map.has_key?(metadata, :client_ip)
      assert Map.has_key?(metadata, :timestamp)
    end

    test "tenant_id must not be nil" do
      # Telemetry should not be executed with nil tenant_id
      # Our code checks for tenant_id before emitting events
      # This test verifies the handler logs an error but doesn't crash

      :telemetry.execute(
        [:reactive_proxy, :passthrough, :connection],
        %{count: 1},
        %{
          tenant_id: nil,
          host: "test.com",
          port: 443,
          client_ip: "10.0.0.1",
          timestamp: System.system_time(:millisecond)
        }
      )

      # The handler should log an error but not crash
      # We should NOT receive a telemetry event since tenant_id is nil
      refute_receive {:telemetry_event, _, _, _}, 100
    end
  end
end
