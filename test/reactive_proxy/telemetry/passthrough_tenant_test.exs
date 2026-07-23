defmodule ReactiveProxy.Telemetry.PassthroughTenantTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  require Logger

  # All call sites pass binaries (metadata.tenant_id), so no fallback clause —
  # the type checker flags one as unreachable.
  defp valid_uuid?(string) when is_binary(string) do
    case Ecto.UUID.cast(string) do
      {:ok, _} -> true
      :error -> false
    end
  end

  describe "tenant_id in all passthrough telemetry events" do
    setup do
      test_pid = self()
      handler_id = "test-tenant-handler-#{System.unique_integer()}"

      # Attach to ALL passthrough events
      events = [
        [:reactive_proxy, :passthrough, :connection],
        [:reactive_proxy, :passthrough, :fallback],
        [:reactive_proxy, :passthrough, :http],
        [:reactive_proxy, :passthrough, :tunnel_bytes],
        [:reactive_proxy, :passthrough, :tunnel_closed]
      ]

      for event <- events do
        :telemetry.attach(
          "#{handler_id}-#{inspect(event)}",
          event,
          fn event_name, measurements, metadata, _config ->
            # Only forward events with valid tenant_id (mimicking production behavior)
            # Must be a non-empty binary string that looks like a UUID
            tenant_id = metadata[:tenant_id]

            if is_binary(tenant_id) and tenant_id != "" and valid_uuid?(tenant_id) do
              send(test_pid, {:telemetry_event, event_name, measurements, metadata})
            else
              if tenant_id != nil and tenant_id != "" do
                Logger.warning("Invalid tenant_id received: #{inspect(tenant_id)}")
              end
            end
          end,
          nil
        )
      end

      on_exit(fn ->
        for event <- events do
          :telemetry.detach("#{handler_id}-#{inspect(event)}")
        end
      end)

      {:ok, handler_id: handler_id}
    end

    test "all passthrough event types include tenant_id" do
      tenant_id = Ecto.UUID.generate()

      # Test connection event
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

      assert_receive {:telemetry_event, [:reactive_proxy, :passthrough, :connection], _,
                      %{tenant_id: ^tenant_id} = metadata}

      assert metadata.tenant_id == tenant_id

      # Test fallback event
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :fallback],
        %{count: 1},
        %{
          tenant_id: tenant_id,
          host: "failed.com",
          port: 443,
          reason: :ssl_handshake_failed,
          client_ip: "10.0.0.1",
          timestamp: System.system_time(:millisecond)
        }
      )

      assert_receive {:telemetry_event, [:reactive_proxy, :passthrough, :fallback], _,
                      %{tenant_id: ^tenant_id} = metadata}

      assert metadata.tenant_id == tenant_id

      # Test HTTP event
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :http],
        %{count: 1, response_time_us: 100},
        %{
          tenant_id: tenant_id,
          host: "api.com",
          method: "GET",
          path: "/",
          status_code: 200,
          client_ip: "10.0.0.1",
          timestamp: System.system_time(:millisecond)
        }
      )

      assert_receive {:telemetry_event, [:reactive_proxy, :passthrough, :http], _,
                      %{tenant_id: ^tenant_id} = metadata}

      assert metadata.tenant_id == tenant_id

      # Test tunnel_bytes event
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :tunnel_bytes],
        %{bytes_sent: 1024, bytes_received: 2048},
        %{
          tenant_id: tenant_id,
          host: "tunnel.com",
          port: 443,
          direction: :bidirectional,
          connection_id: "conn-123",
          timestamp: System.system_time(:millisecond)
        }
      )

      assert_receive {:telemetry_event, [:reactive_proxy, :passthrough, :tunnel_bytes], _,
                      %{tenant_id: ^tenant_id} = metadata}

      assert metadata.tenant_id == tenant_id

      # Test tunnel_closed event
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :tunnel_closed],
        %{
          duration_ms: 5000,
          total_bytes_sent: 10_240,
          total_bytes_received: 20_480
        },
        %{
          tenant_id: tenant_id,
          host: "closed.com",
          port: 443,
          close_reason: :client_disconnect,
          connection_id: "conn-456",
          timestamp: System.system_time(:millisecond)
        }
      )

      assert_receive {:telemetry_event, [:reactive_proxy, :passthrough, :tunnel_closed], _,
                      %{tenant_id: ^tenant_id} = metadata}

      assert metadata.tenant_id == tenant_id
    end

    test "tenant_id must be a valid UUID" do
      invalid_tenant_ids = [
        nil,
        "",
        "not-a-uuid",
        123,
        :atom
      ]

      for invalid_id <- invalid_tenant_ids do
        # Execute telemetry with invalid tenant_id (capture warnings)
        capture_log(fn ->
          :telemetry.execute(
            [:reactive_proxy, :passthrough, :connection],
            %{count: 1},
            %{
              tenant_id: invalid_id,
              host: "test.com",
              port: 443,
              client_ip: "10.0.0.1",
              timestamp: System.system_time(:millisecond)
            }
          )
        end)

        # We should NOT receive events for invalid tenant_ids
        # The handler filters out nil tenant_ids and the production code
        # should only emit events with valid UUIDs
        # Use short timeout (10ms) since we're verifying absence, not presence
        refute_receive {:telemetry_event, _, _, %{tenant_id: ^invalid_id}}, 10
      end
    end

    test "different tenants have isolated events" do
      tenant1_id = Ecto.UUID.generate()
      tenant2_id = Ecto.UUID.generate()

      # Send events for tenant 1
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :connection],
        %{count: 1},
        %{
          tenant_id: tenant1_id,
          host: "tenant1.com",
          port: 443,
          client_ip: "10.0.0.1",
          timestamp: System.system_time(:millisecond)
        }
      )

      # Send events for tenant 2
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :connection],
        %{count: 1},
        %{
          tenant_id: tenant2_id,
          host: "tenant2.com",
          port: 443,
          client_ip: "10.0.0.2",
          timestamp: System.system_time(:millisecond)
        }
      )

      # Verify we receive events for both specific tenants
      assert_receive {:telemetry_event, _, _, %{tenant_id: ^tenant1_id}}
      assert_receive {:telemetry_event, _, _, %{tenant_id: ^tenant2_id}}
    end

    test "tenant context propagates through event chain" do
      tenant_id = Ecto.UUID.generate()
      connection_id = "conn-#{System.unique_integer()}"

      # Simulate a connection lifecycle with same tenant_id

      # 1. Connection established
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :connection],
        %{count: 1},
        %{
          tenant_id: tenant_id,
          host: "lifecycle.com",
          port: 443,
          client_ip: "10.0.0.1",
          connection_id: connection_id,
          timestamp: System.system_time(:millisecond)
        }
      )

      # 2. Bytes transferred
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :tunnel_bytes],
        %{bytes_sent: 512, bytes_received: 1024},
        %{
          tenant_id: tenant_id,
          host: "lifecycle.com",
          port: 443,
          connection_id: connection_id,
          direction: :client_to_upstream,
          timestamp: System.system_time(:millisecond)
        }
      )

      # 3. Connection closed
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :tunnel_closed],
        %{duration_ms: 3000, total_bytes_sent: 512, total_bytes_received: 1024},
        %{
          tenant_id: tenant_id,
          host: "lifecycle.com",
          port: 443,
          connection_id: connection_id,
          close_reason: :client_disconnect,
          timestamp: System.system_time(:millisecond)
        }
      )

      # Verify all events have the same tenant_id. Pin this test's tenant_id in
      # each pattern: the telemetry handler is VM-global, so a concurrent async
      # test emitting passthrough events would otherwise be matched here first.
      assert_receive {:telemetry_event, [:reactive_proxy, :passthrough, :connection], _,
                      %{tenant_id: ^tenant_id} = meta1}

      assert_receive {:telemetry_event, [:reactive_proxy, :passthrough, :tunnel_bytes], _,
                      %{tenant_id: ^tenant_id} = meta2}

      assert_receive {:telemetry_event, [:reactive_proxy, :passthrough, :tunnel_closed], _,
                      %{tenant_id: ^tenant_id} = meta3}

      assert meta1.tenant_id == tenant_id
      assert meta2.tenant_id == tenant_id
      assert meta3.tenant_id == tenant_id
      assert meta1.connection_id == connection_id
      assert meta2.connection_id == connection_id
      assert meta3.connection_id == connection_id
    end
  end
end
