defmodule ReactiveProxy.Proxy.ConnectionRecorderTest do
  @moduledoc """
  Unit tests for ConnectionRecorder.

  Tests recording of inbound/outbound connections with stats, auth_method,
  initial_window_size, server_cert_san, and close_reason values.

  Uses async: false and auto sandbox mode because ConnectionRecorder
  spawns Tasks that write to TrafficRepo, which needs to see tenant
  partitions created via Repo.
  """
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.ConnectionRecorder
  alias ReactiveProxy.TrafficRepo

  import Ecto.Query

  setup_all do
    # Use auto mode so both Repo and TrafficRepo see the same committed data.
    Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.Repo, :auto)
    Ecto.Adapters.SQL.Sandbox.mode(TrafficRepo, :auto)

    tenant = ReactiveProxy.TestHelpers.create_tenant()

    # CreateTenantPartitions skips partition creation in test environment
    # (sandbox pool detected), so we create them manually here.
    alias ReactiveProxy.Partition.Manager

    for table_type <- [:inbound_connections, :outbound_connections] do
      Manager.create_tenant_partition(table_type, tenant.id)
      Manager.create_default_partition(table_type, tenant.id)
      Manager.ensure_future_partitions(table_type, tenant.id, 1)
    end

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.Repo, :auto)
      Ecto.Adapters.SQL.Sandbox.mode(TrafficRepo, :auto)

      dumped_id = Ecto.UUID.dump!(tenant.id)
      TrafficRepo.query!("DELETE FROM inbound_connections WHERE tenant_id = $1", [dumped_id])
      TrafficRepo.query!("DELETE FROM outbound_connections WHERE tenant_id = $1", [dumped_id])

      # Reset sandbox modes
      Ecto.Adapters.SQL.Sandbox.mode(ReactiveProxy.Repo, :manual)
      Ecto.Adapters.SQL.Sandbox.mode(TrafficRepo, :manual)
    end)

    %{tenant: tenant}
  end

  # Helper to wait for async Task.start to complete
  defp wait_for_async(timeout \\ 300), do: Process.sleep(timeout)

  defp get_inbound(id) do
    from(c in "inbound_connections",
      where: c.id == type(^id, :binary_id),
      select: %{
        id: type(c.id, :string),
        connection_id: c.connection_id,
        connection_type: c.connection_type,
        client_ip: c.client_ip,
        client_port: c.client_port,
        target_host: c.target_host,
        target_port: c.target_port,
        connected_at: c.connected_at,
        disconnected_at: c.disconnected_at,
        close_reason: c.close_reason,
        auth_method: c.auth_method,
        total_request_count: c.total_request_count,
        bytes_sent: c.bytes_sent,
        bytes_received: c.bytes_received,
        tls_version: c.tls_version,
        cipher_suite: c.cipher_suite,
        alpn_protocol: c.alpn_protocol,
        sni_hostname: c.sni_hostname
      }
    )
    |> TrafficRepo.one()
  end

  defp get_outbound(id) do
    from(c in "outbound_connections",
      where: c.id == type(^id, :binary_id),
      select: %{
        id: type(c.id, :string),
        pool_type: c.pool_type,
        host: c.host,
        port: c.port,
        scheme: c.scheme,
        connected_at: c.connected_at,
        disconnected_at: c.disconnected_at,
        close_reason: c.close_reason,
        initial_window_size: c.initial_window_size,
        server_cert_san: c.server_cert_san,
        total_request_count: c.total_request_count,
        connection_reuse_count: c.connection_reuse_count,
        bytes_sent: c.bytes_sent,
        bytes_received: c.bytes_received,
        tls_version: c.tls_version,
        max_concurrent_streams: c.max_concurrent_streams
      }
    )
    |> TrafficRepo.one()
  end

  describe "record_inbound_open/1" do
    test "inserts inbound connection record and returns UUID", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_inbound_open(%{
          connection_id: "12345",
          connection_type: :https,
          client_ip: "192.168.1.100",
          client_port: 54321,
          target_host: "example.com",
          target_port: 443,
          tenant_id: tenant.id
        })

      assert is_binary(id)
      assert {:ok, _} = Ecto.UUID.cast(id)

      wait_for_async()
      conn = get_inbound(id)

      assert conn.id == id
      assert conn.connection_id == "12345"
      assert conn.connection_type == "https"
      assert conn.client_ip == "192.168.1.100"
      assert conn.client_port == 54321
      assert conn.target_host == "example.com"
      assert conn.target_port == 443
      assert conn.connected_at != nil
      assert conn.disconnected_at == nil
      assert conn.close_reason == nil
    end

    test "records auth_method when provided", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_inbound_open(%{
          connection_id: "12346",
          connection_type: :https,
          client_ip: "10.0.0.1",
          client_port: 9999,
          target_host: "api.example.com",
          target_port: 443,
          tenant_id: tenant.id,
          auth_method: "basic"
        })

      wait_for_async()
      conn = get_inbound(id)
      assert conn.auth_method == "basic"
    end

    test "records TLS info when provided", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_inbound_open(%{
          connection_id: "12347",
          connection_type: :https,
          client_ip: "10.0.0.2",
          client_port: 8888,
          target_host: "secure.example.com",
          target_port: 443,
          tenant_id: tenant.id,
          tls_version: "TLSv1.3",
          cipher_suite: "TLS_AES_256_GCM_SHA384",
          alpn_protocol: "h2",
          sni_hostname: "secure.example.com"
        })

      wait_for_async()
      conn = get_inbound(id)
      assert conn.tls_version == "TLSv1.3"
      assert conn.cipher_suite == "TLS_AES_256_GCM_SHA384"
      assert conn.alpn_protocol == "h2"
      assert conn.sni_hostname == "secure.example.com"
    end

    test "omits nil optional fields", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_inbound_open(%{
          connection_id: "12348",
          connection_type: :http,
          client_ip: "10.0.0.3",
          client_port: 7777,
          target_host: "plain.example.com",
          target_port: 80,
          tenant_id: tenant.id
        })

      wait_for_async()
      conn = get_inbound(id)
      assert conn.auth_method == nil
      assert conn.tls_version == nil
      assert conn.cipher_suite == nil
    end
  end

  describe "record_inbound_close/3" do
    test "updates disconnected_at and close_reason", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_inbound_open(%{
          connection_id: "20001",
          connection_type: :http,
          client_ip: "10.0.0.10",
          client_port: 5000,
          target_host: "close-test.com",
          target_port: 80,
          tenant_id: tenant.id
        })

      wait_for_async()

      ConnectionRecorder.record_inbound_close(id, :normal)
      wait_for_async()

      conn = get_inbound(id)
      assert conn.disconnected_at != nil
      assert conn.close_reason == "normal"
    end

    test "records stats at close time", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_inbound_open(%{
          connection_id: "20002",
          connection_type: :https,
          client_ip: "10.0.0.11",
          client_port: 5001,
          target_host: "stats-test.com",
          target_port: 443,
          tenant_id: tenant.id
        })

      wait_for_async()

      ConnectionRecorder.record_inbound_close(id, :normal, %{
        request_count: 42,
        bytes_sent: 1_048_576,
        bytes_received: 524_288
      })

      wait_for_async()

      conn = get_inbound(id)
      assert conn.total_request_count == 42
      assert conn.bytes_sent == 1_048_576
      assert conn.bytes_received == 524_288
    end

    test "skips zero stats (DB defaults are already 0)", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_inbound_open(%{
          connection_id: "20003",
          connection_type: :http,
          client_ip: "10.0.0.12",
          client_port: 5002,
          target_host: "zero-stats.com",
          target_port: 80,
          tenant_id: tenant.id
        })

      wait_for_async()

      ConnectionRecorder.record_inbound_close(id, :idle_timeout, %{
        request_count: 0,
        bytes_sent: 0,
        bytes_received: 0
      })

      wait_for_async()

      conn = get_inbound(id)
      assert conn.close_reason == "idle_timeout"
      assert conn.total_request_count == 0
      assert conn.bytes_sent == 0
      assert conn.bytes_received == 0
    end

    test "supports various close_reason values", %{tenant: tenant} do
      reasons = [
        :normal,
        :idle_timeout,
        :client_closed,
        :error,
        :handshake_error,
        :upstream_connection_failed
      ]

      for reason <- reasons do
        id =
          ConnectionRecorder.record_inbound_open(%{
            connection_id: to_string(:erlang.unique_integer([:positive])),
            connection_type: :http,
            client_ip: "10.0.0.20",
            client_port: :erlang.unique_integer([:positive]) |> rem(60000) |> abs(),
            target_host: "reason-test.com",
            target_port: 80,
            tenant_id: tenant.id
          })

        wait_for_async()
        ConnectionRecorder.record_inbound_close(id, reason)
        wait_for_async()

        conn = get_inbound(id)
        assert conn.close_reason == to_string(reason), "Expected close_reason #{reason}"
      end
    end
  end

  describe "record_outbound_open/1" do
    test "inserts outbound connection record and returns UUID", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_outbound_open(%{
          pool_type: :http2,
          host: "upstream.example.com",
          port: 443,
          scheme: :https,
          tenant_id: tenant.id
        })

      assert is_binary(id)
      assert {:ok, _} = Ecto.UUID.cast(id)

      wait_for_async()
      conn = get_outbound(id)

      assert conn.id == id
      assert conn.pool_type == "http2"
      assert conn.host == "upstream.example.com"
      assert conn.port == 443
      assert conn.scheme == "https"
      assert conn.connected_at != nil
      assert conn.disconnected_at == nil
      assert conn.close_reason == nil
    end

    test "records initial_window_size for HTTP/2", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_outbound_open(%{
          pool_type: :http2,
          host: "h2.example.com",
          port: 443,
          scheme: :https,
          tenant_id: tenant.id,
          initial_window_size: 65535
        })

      wait_for_async()
      conn = get_outbound(id)
      assert conn.initial_window_size == 65535
    end

    test "records server_cert_san", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_outbound_open(%{
          pool_type: :http2,
          host: "san.example.com",
          port: 443,
          scheme: :https,
          tenant_id: tenant.id,
          server_cert_san: "san.example.com, *.san.example.com"
        })

      wait_for_async()
      conn = get_outbound(id)
      assert conn.server_cert_san == "san.example.com, *.san.example.com"
    end

    test "records TLS info and max_concurrent_streams", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_outbound_open(%{
          pool_type: :http2,
          host: "tls.example.com",
          port: 443,
          scheme: :https,
          tenant_id: tenant.id,
          tls_version: "TLSv1.3",
          max_concurrent_streams: 100
        })

      wait_for_async()
      conn = get_outbound(id)
      assert conn.tls_version == "TLSv1.3"
      assert conn.max_concurrent_streams == 100
    end
  end

  describe "record_outbound_close/3" do
    test "updates disconnected_at and close_reason", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_outbound_open(%{
          pool_type: :http1,
          host: "close-out.example.com",
          port: 80,
          scheme: :http,
          tenant_id: tenant.id
        })

      wait_for_async()

      ConnectionRecorder.record_outbound_close(id, :normal)
      wait_for_async()

      conn = get_outbound(id)
      assert conn.disconnected_at != nil
      assert conn.close_reason == "normal"
    end

    test "records stats and connection_reuse_count at close time", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_outbound_open(%{
          pool_type: :http1,
          host: "stats-out.example.com",
          port: 443,
          scheme: :https,
          tenant_id: tenant.id
        })

      wait_for_async()

      ConnectionRecorder.record_outbound_close(id, :idle_timeout, %{
        request_count: 15,
        bytes_sent: 2_097_152,
        bytes_received: 4_194_304,
        connection_reuse_count: 14
      })

      wait_for_async()

      conn = get_outbound(id)
      assert conn.total_request_count == 15
      assert conn.bytes_sent == 2_097_152
      assert conn.bytes_received == 4_194_304
      assert conn.connection_reuse_count == 14
    end

    test "supports various close_reason values", %{tenant: tenant} do
      reasons = [:normal, :idle_timeout, :pool_eviction, :upstream_closed, :error]

      for reason <- reasons do
        id =
          ConnectionRecorder.record_outbound_open(%{
            pool_type: :http1,
            host: "reason-out.example.com",
            port: 80,
            scheme: :http,
            tenant_id: tenant.id
          })

        wait_for_async()
        ConnectionRecorder.record_outbound_close(id, reason)
        wait_for_async()

        conn = get_outbound(id)
        assert conn.close_reason == to_string(reason), "Expected close_reason #{reason}"
      end
    end
  end

  describe "record_inbound_close/3 with partial stats" do
    test "only writes non-zero, non-nil stat fields", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_inbound_open(%{
          connection_id: "30001",
          connection_type: :http,
          client_ip: "10.0.0.30",
          client_port: 6000,
          target_host: "partial.com",
          target_port: 80,
          tenant_id: tenant.id
        })

      wait_for_async()

      # Only request_count is non-zero
      ConnectionRecorder.record_inbound_close(id, :normal, %{
        request_count: 5,
        bytes_sent: 0,
        bytes_received: nil
      })

      wait_for_async()

      conn = get_inbound(id)
      assert conn.total_request_count == 5
      assert conn.bytes_sent == 0
      assert conn.bytes_received == 0
    end
  end

  describe "record_outbound_close/3 with partial stats" do
    test "only writes non-zero, non-nil stat fields", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_outbound_open(%{
          pool_type: :http2,
          host: "partial-out.com",
          port: 443,
          scheme: :https,
          tenant_id: tenant.id
        })

      wait_for_async()

      # Only bytes_received is non-zero
      ConnectionRecorder.record_outbound_close(id, :normal, %{
        request_count: 0,
        bytes_sent: nil,
        bytes_received: 1024,
        connection_reuse_count: 0
      })

      wait_for_async()

      conn = get_outbound(id)
      assert conn.total_request_count == 0
      assert conn.bytes_sent == 0
      assert conn.bytes_received == 1024
      assert conn.connection_reuse_count == 0
    end
  end
end
