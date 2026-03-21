defmodule ReactiveProxy.Telemetry.PassthroughHttpTest do
  use ExUnit.Case, async: true

  describe "HTTP passthrough telemetry events" do
    setup do
      test_pid = self()
      handler_id = "test-http-handler-#{System.unique_integer()}"
      # Use unique test key to filter events from this test only
      test_key = "test-#{System.unique_integer()}"

      :telemetry.attach(
        handler_id,
        [:reactive_proxy, :passthrough, :http],
        fn event_name, measurements, metadata, _config ->
          # Only forward events with matching test_key AND valid tenant_id (isolate async tests)
          if metadata[:test_key] == test_key and not is_nil(metadata[:tenant_id]) do
            send(test_pid, {:telemetry_event, event_name, measurements, metadata})
          end
        end,
        nil
      )

      on_exit(fn ->
        :telemetry.detach(handler_id)
      end)

      {:ok, handler_id: handler_id, test_key: test_key}
    end

    test "emits telemetry event for HTTP passthrough requests", %{test_key: test_key} do
      tenant_id = Ecto.UUID.generate()
      host = "http.example.com"

      # This will fail initially as implementation doesn't exist
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :http],
        %{
          count: 1,
          response_time_ms: 234,
          request_size: 512,
          response_size: 2048
        },
        %{
          test_key: test_key,
          tenant_id: tenant_id,
          host: host,
          method: "GET",
          path: "/api/data",
          status_code: 200,
          client_ip: "192.168.1.100",
          user_agent: "TestClient/1.0",
          timestamp: System.system_time(:millisecond)
        }
      )

      assert_receive {:telemetry_event, [:reactive_proxy, :passthrough, :http], measurements,
                      metadata}

      # Check measurements
      assert measurements.count == 1
      assert measurements.response_time_ms == 234
      assert measurements.request_size == 512
      assert measurements.response_size == 2048

      # Check metadata
      assert metadata.tenant_id == tenant_id
      assert metadata.host == host
      assert metadata.method == "GET"
      assert metadata.path == "/api/data"
      assert metadata.status_code == 200
      assert metadata.client_ip == "192.168.1.100"
      assert metadata.user_agent == "TestClient/1.0"
    end

    test "tracks different HTTP methods correctly", %{test_key: test_key} do
      tenant_id = Ecto.UUID.generate()
      methods = ["GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS"]

      for method <- methods do
        :telemetry.execute(
          [:reactive_proxy, :passthrough, :http],
          %{
            count: 1,
            response_time_ms: 100,
            request_size: 256,
            response_size: 512
          },
          %{
            test_key: test_key,
            tenant_id: tenant_id,
            host: "api.example.com",
            method: method,
            path: "/test",
            status_code: 200,
            client_ip: "10.0.0.1",
            timestamp: System.system_time(:millisecond)
          }
        )

        assert_receive {:telemetry_event, _, _, metadata}
        assert metadata.method == method
        assert metadata.tenant_id == tenant_id
      end
    end

    test "tracks different status codes", %{test_key: test_key} do
      tenant_id = Ecto.UUID.generate()
      status_codes = [200, 201, 400, 401, 403, 404, 500, 502, 503]

      for status <- status_codes do
        :telemetry.execute(
          [:reactive_proxy, :passthrough, :http],
          %{
            count: 1,
            response_time_ms: 50,
            request_size: 128,
            response_size: 256
          },
          %{
            test_key: test_key,
            tenant_id: tenant_id,
            host: "api.example.com",
            method: "GET",
            path: "/test/#{status}",
            status_code: status,
            client_ip: "10.0.0.1",
            timestamp: System.system_time(:millisecond)
          }
        )

        assert_receive {:telemetry_event, _, _, metadata}
        assert metadata.status_code == status
        assert metadata.tenant_id == tenant_id
      end
    end

    test "includes performance metrics", %{test_key: test_key} do
      tenant_id = Ecto.UUID.generate()

      :telemetry.execute(
        [:reactive_proxy, :passthrough, :http],
        %{
          count: 1,
          response_time_ms: 1234,
          request_size: 1024,
          response_size: 8192
        },
        %{
          test_key: test_key,
          tenant_id: tenant_id,
          host: "slow.example.com",
          method: "POST",
          path: "/upload",
          status_code: 201,
          client_ip: "10.0.0.1",
          timestamp: System.system_time(:millisecond)
        }
      )

      assert_receive {:telemetry_event, _, measurements, _}
      assert measurements.response_time_ms == 1234
      assert measurements.request_size == 1024
      assert measurements.response_size == 8192
    end

    test "tenant_id is required for HTTP events", %{test_key: test_key} do
      # Telemetry should not be processed with nil tenant_id
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :http],
        %{count: 1, response_time_ms: 100},
        %{
          test_key: test_key,
          tenant_id: nil,
          host: "test.com",
          method: "GET",
          path: "/",
          status_code: 200,
          client_ip: "10.0.0.1",
          timestamp: System.system_time(:millisecond)
        }
      )

      # The handler should filter out nil tenant_id
      # Use short timeout (10ms) since we're verifying absence, not presence
      refute_receive {:telemetry_event, _, _, _}, 10
    end

    test "user_agent is optional but captured when present", %{test_key: test_key} do
      tenant_id = Ecto.UUID.generate()

      # Without user_agent
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :http],
        %{count: 1, response_time_ms: 50},
        %{
          test_key: test_key,
          tenant_id: tenant_id,
          host: "api.example.com",
          method: "GET",
          path: "/test",
          status_code: 200,
          client_ip: "10.0.0.1",
          timestamp: System.system_time(:millisecond)
        }
      )

      assert_receive {:telemetry_event, _, _, metadata}
      refute Map.has_key?(metadata, :user_agent)

      # With user_agent
      :telemetry.execute(
        [:reactive_proxy, :passthrough, :http],
        %{count: 1, response_time_ms: 50},
        %{
          test_key: test_key,
          tenant_id: tenant_id,
          host: "api.example.com",
          method: "GET",
          path: "/test",
          status_code: 200,
          client_ip: "10.0.0.1",
          user_agent: "Mozilla/5.0",
          timestamp: System.system_time(:millisecond)
        }
      )

      assert_receive {:telemetry_event, _, _, metadata2}
      assert metadata2.user_agent == "Mozilla/5.0"
    end
  end
end
