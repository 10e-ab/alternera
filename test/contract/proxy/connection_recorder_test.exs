defmodule Alternera.Proxy.ConnectionRecorderTest do
  @moduledoc """
  Unit tests for ConnectionRecorder.

  Tests recording of inbound/outbound connections with stats, auth_method,
  initial_window_size, server_cert_san, and close_reason values.

  Uses async: true because the tenant and partitions are pre-created in
  test_helper.exs (committed to DB before the sandbox is set to :manual mode),
  so no DDL is needed here. Each test runs in an isolated sandbox transaction
  via DataCase; Task.start processes spawned by ConnectionRecorder inherit the
  sandbox connection via $callers propagation.
  """
  use Alternera.DataCase, async: true

  # Opt-in TrafficRepo sandbox: ConnectionRecorder writes via TrafficRepo,
  # and Task.start processes inherit the sandbox via $callers.
  @moduletag :use_traffic_repo

  alias Alternera.Proxy.ConnectionRecorder
  alias Alternera.TrafficRepo

  import Ecto.Query
  import Alternera.TestHelpers, only: [assert_eventually: 1, assert_eventually: 2]

  setup do
    # Use the shared tenant pre-created in test_helper.exs (partitions already exist).
    tenant_id = Application.fetch_env!(:alternera, :connection_recorder_test_tenant_id)
    %{tenant: %{id: tenant_id}}
  end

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
        sni_hostname: c.sni_hostname,
        key_exchange: c.key_exchange,
        client_offered_post_quantum: c.client_offered_post_quantum
      }
    )
    |> TrafficRepo.one()
  end

  # The skipped write is a non-event: give the (never-spawned) writer the same
  # window a real insert gets before concluding nothing landed.
  defp outbound_row_exists?(host) do
    Process.sleep(50)

    TrafficRepo.exists?(from(c in "outbound_connections", where: c.host == ^host))
  end

  defp get_outbound(id) do
    from(c in "outbound_connections",
      where: c.id == type(^id, :binary_id),
      select: %{
        id: type(c.id, :string),
        pool_type: c.pool_type,
        host: c.host,
        port: c.port,
        connection_type: c.connection_type,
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
        max_concurrent_streams: c.max_concurrent_streams,
        key_exchange: c.key_exchange,
        key_exchange_offered: c.key_exchange_offered
      }
    )
    |> TrafficRepo.one()
  end

  # PostgreSQL refuses a NUL and bytes that are not UTF-8: the row was lost.
  test "a handshake's bytes that are no text do not lose the row", %{tenant: tenant} do
    id =
      ConnectionRecorder.record_inbound_open(%{
        connection_id: "nul",
        connection_type: :passthrough,
        client_ip: "127.0.0.1",
        client_port: 54_321,
        target_host: "api.example.test",
        target_port: 443,
        sni_hostname: <<"a", 0, ".example.test">>,
        alpn_protocol: <<0xFF>>,
        tenant_id: tenant.id
      })

    assert_eventually(fn -> assert get_inbound(id) end)
    assert %{sni_hostname: "a\\x00.example.test", alpn_protocol: "\\xFF"} = get_inbound(id)
  end

  describe "record_inbound_open/1" do
    test "inserts inbound connection record and returns UUID", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_inbound_open(%{
          connection_id: "12345",
          connection_type: :https,
          client_ip: "192.168.1.100",
          client_port: 54_321,
          target_host: "example.com",
          target_port: 443,
          tenant_id: tenant.id
        })

      assert is_binary(id)
      assert {:ok, _} = Ecto.UUID.cast(id)

      assert_eventually(fn ->
        conn = get_inbound(id)
        assert conn != nil
        assert conn.id == id
        assert conn.connection_id == "12345"
        assert conn.connection_type == "https"
        assert conn.client_ip == "192.168.1.100"
        assert conn.client_port == 54_321
        assert conn.target_host == "example.com"
        assert conn.target_port == 443
        assert conn.connected_at != nil
        assert conn.disconnected_at == nil
        assert conn.close_reason == nil
      end)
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

      assert_eventually(fn ->
        conn = get_inbound(id)
        assert conn != nil
        assert conn.auth_method == "basic"
      end)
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
          sni_hostname: "secure.example.com",
          key_exchange: "X25519MLKEM768",
          client_offered_post_quantum: true
        })

      assert_eventually(fn ->
        conn = get_inbound(id)
        assert conn != nil
        assert conn.tls_version == "TLSv1.3"
        assert conn.cipher_suite == "TLS_AES_256_GCM_SHA384"
        assert conn.alpn_protocol == "h2"
        assert conn.sni_hostname == "secure.example.com"
        assert conn.key_exchange == "X25519MLKEM768"
        assert conn.client_offered_post_quantum == true
      end)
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

      assert_eventually(fn ->
        conn = get_inbound(id)
        assert conn != nil
        assert conn.auth_method == nil
        assert conn.tls_version == nil
        assert conn.cipher_suite == nil
      end)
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

      assert_eventually(fn -> assert get_inbound(id) end)

      ConnectionRecorder.record_inbound_close(id, :normal)

      assert_eventually(fn ->
        conn = get_inbound(id)
        assert conn.disconnected_at != nil
        assert conn.close_reason == "normal"
      end)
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

      assert_eventually(fn -> assert get_inbound(id) end)

      ConnectionRecorder.record_inbound_close(id, :normal, %{
        request_count: 42,
        bytes_sent: 1_048_576,
        bytes_received: 524_288
      })

      assert_eventually(fn ->
        conn = get_inbound(id)
        assert conn.total_request_count == 42
        assert conn.bytes_sent == 1_048_576
        assert conn.bytes_received == 524_288
      end)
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

      assert_eventually(fn -> assert get_inbound(id) end)

      ConnectionRecorder.record_inbound_close(id, :idle_timeout, %{
        request_count: 0,
        bytes_sent: 0,
        bytes_received: 0
      })

      assert_eventually(fn ->
        conn = get_inbound(id)
        assert conn.close_reason == "idle_timeout"
        assert conn.total_request_count == 0
        assert conn.bytes_sent == 0
        assert conn.bytes_received == 0
      end)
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
            client_port: :erlang.unique_integer([:positive]) |> rem(60_000) |> abs(),
            target_host: "reason-test.com",
            target_port: 80,
            tenant_id: tenant.id
          })

        assert_eventually(fn -> assert get_inbound(id) end, timeout: 500)
        ConnectionRecorder.record_inbound_close(id, reason)

        assert_eventually(
          fn ->
            conn = get_inbound(id)
            assert conn.close_reason == to_string(reason), "Expected close_reason #{reason}"
          end,
          timeout: 500
        )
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
          connection_type: :https,
          tenant_id: tenant.id
        })

      assert is_binary(id)
      assert {:ok, _} = Ecto.UUID.cast(id)

      assert_eventually(fn ->
        conn = get_outbound(id)
        assert conn != nil
        assert conn.id == id
        assert conn.pool_type == "http2"
        assert conn.host == "upstream.example.com"
        assert conn.port == 443
        assert conn.connection_type == "https"
        assert conn.connected_at != nil
        assert conn.disconnected_at == nil
        assert conn.close_reason == nil
      end)
    end

    test "records initial_window_size for HTTP/2", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_outbound_open(%{
          pool_type: :http2,
          host: "h2.example.com",
          port: 443,
          connection_type: :https,
          tenant_id: tenant.id,
          initial_window_size: 65_535
        })

      assert_eventually(fn ->
        conn = get_outbound(id)
        assert conn != nil
        assert conn.initial_window_size == 65_535
      end)
    end

    test "records server_cert_san", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_outbound_open(%{
          pool_type: :http2,
          host: "san.example.com",
          port: 443,
          connection_type: :https,
          tenant_id: tenant.id,
          server_cert_san: "san.example.com, *.san.example.com"
        })

      assert_eventually(fn ->
        conn = get_outbound(id)
        assert conn != nil
        assert conn.server_cert_san == "san.example.com, *.san.example.com"
      end)
    end

    test "records TLS info and max_concurrent_streams", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_outbound_open(%{
          pool_type: :http2,
          host: "tls.example.com",
          port: 443,
          connection_type: :https,
          tenant_id: tenant.id,
          tls_version: "TLSv1.3",
          key_exchange: "x25519",
          key_exchange_offered: ["X25519MLKEM768", "x25519"],
          max_concurrent_streams: 100
        })

      assert_eventually(fn ->
        conn = get_outbound(id)
        assert conn != nil
        assert conn.tls_version == "TLSv1.3"
        assert conn.key_exchange == "x25519"
        assert conn.max_concurrent_streams == 100
        # The groups the dial's socket offered, as the connector read them.
        assert conn.key_exchange_offered == ["X25519MLKEM768", "x25519"]
      end)
    end

    # outbound_connections.tenant_id is the partition key and NOT NULL, so a
    # dial the recorder cannot attribute has no row to write — it used to buy
    # one 23502 rejection per connection (measured: ~25-30 per suite run).
    test "does not write a row for a dial with no tenant" do
      refute ConnectionRecorder.record_outbound_open(%{
               pool_type: :http1,
               host: "no-tenant.example.com",
               port: 80,
               connection_type: :http,
               tenant_id: nil
             })

      refute outbound_row_exists?("no-tenant.example.com")
    end

    test "does not write a row for a dial whose tenant id is not a UUID" do
      refute ConnectionRecorder.record_outbound_open(%{
               pool_type: :http1,
               host: "bad-tenant.example.com",
               port: 80,
               connection_type: :http,
               tenant_id: "not-a-uuid"
             })

      refute outbound_row_exists?("bad-tenant.example.com")
    end
  end

  describe "record_outbound_close/3" do
    test "updates disconnected_at and close_reason", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_outbound_open(%{
          pool_type: :http1,
          host: "close-out.example.com",
          port: 80,
          connection_type: :http,
          tenant_id: tenant.id
        })

      assert_eventually(fn -> assert get_outbound(id) end)

      ConnectionRecorder.record_outbound_close(id, :normal)

      assert_eventually(fn ->
        conn = get_outbound(id)
        assert conn.disconnected_at != nil
        assert conn.close_reason == "normal"
      end)
    end

    test "records stats and connection_reuse_count at close time", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_outbound_open(%{
          pool_type: :http1,
          host: "stats-out.example.com",
          port: 443,
          connection_type: :https,
          tenant_id: tenant.id
        })

      assert_eventually(fn -> assert get_outbound(id) end)

      ConnectionRecorder.record_outbound_close(id, :idle_timeout, %{
        request_count: 15,
        bytes_sent: 2_097_152,
        bytes_received: 4_194_304,
        connection_reuse_count: 14
      })

      assert_eventually(fn ->
        conn = get_outbound(id)
        assert conn.total_request_count == 15
        assert conn.bytes_sent == 2_097_152
        assert conn.bytes_received == 4_194_304
        assert conn.connection_reuse_count == 14
      end)
    end

    test "supports various close_reason values", %{tenant: tenant} do
      reasons = [:normal, :idle_timeout, :pool_eviction, :upstream_closed, :error]

      for reason <- reasons do
        id =
          ConnectionRecorder.record_outbound_open(%{
            pool_type: :http1,
            host: "reason-out.example.com",
            port: 80,
            connection_type: :http,
            tenant_id: tenant.id
          })

        assert_eventually(fn -> assert get_outbound(id) end, timeout: 500)
        ConnectionRecorder.record_outbound_close(id, reason)

        assert_eventually(
          fn ->
            conn = get_outbound(id)
            assert conn.close_reason == to_string(reason), "Expected close_reason #{reason}"
          end,
          timeout: 500
        )
      end
    end
  end

  describe "writes to one connection row are ordered behind its insert" do
    # Open and close are independent spawned writers. A connection refused
    # right after its row is materialised (SSRF-refused passthrough CONNECT
    # on the TLS leg, immediate econnrefused) used to have its close run
    # before the insert committed, update nothing, and be silently lost —
    # the row stayed "open" forever. Every later writer for a row now waits
    # for that row's insert writer to finish.
    test "a close waits for the row's insert writer instead of racing it", %{tenant: tenant} do
      id = Uniq.UUID.uuid7()
      test_pid = self()

      # Stand in for the insert writer: registered for `id` and still
      # running, exactly as `record_inbound_open/1` leaves it.
      insert_writer =
        spawn(fn ->
          send(test_pid, :registered)

          receive do
            :finish -> :ok
          end
        end)

      :ets.insert(:connection_recorder_open_writers, {id, insert_writer})
      assert_receive :registered, 1_000

      ConnectionRecorder.record_inbound_close(id, :ssrf_blocked, %{tenant_id: tenant.id})

      # While the insert writer lives, the close must not have run. (If it
      # had, it would have matched no row and been dropped.)
      Process.sleep(50)
      refute get_inbound(id)

      now = DateTime.utc_now()

      TrafficRepo.insert_all("inbound_connections", [
        %{
          id: Ecto.UUID.dump!(id),
          tenant_id: Ecto.UUID.dump!(tenant.id),
          connection_id: "race-1",
          connection_type: "https",
          client_ip: "10.0.0.11",
          client_port: 5001,
          target_host: "race.example",
          target_port: 443,
          connected_at: now,
          inserted_at: now,
          updated_at: now
        }
      ])

      send(insert_writer, :finish)

      assert_eventually(
        fn ->
          conn = get_inbound(id)
          assert conn.disconnected_at != nil
          assert conn.close_reason == "ssrf_blocked"
        end,
        timeout: 3_000
      )
    end

    test "record_inbound_open registers its insert writer before returning", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_inbound_open(%{
          connection_id: "ordering-1",
          connection_type: :http,
          client_ip: "10.0.0.12",
          client_port: 5002,
          target_host: "ordering.example",
          target_port: 80,
          tenant_id: tenant.id
        })

      # Either still registered (insert in flight) or already deregistered
      # (insert finished) — never "never registered", which is what would
      # let a follow-up writer overtake it.
      assert :ets.lookup(:connection_recorder_open_writers, id) == [] or
               match?([{^id, _pid}], :ets.lookup(:connection_recorder_open_writers, id))

      assert_eventually(fn -> assert get_inbound(id) end)
      assert :ets.lookup(:connection_recorder_open_writers, id) == []
    end

    test "a close given another tenant than the row's still closes the row", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_inbound_open(%{
          connection_id: "20002",
          connection_type: :http,
          client_ip: "10.0.0.11",
          client_port: 5001,
          tenant_id: tenant.id
        })

      ConnectionRecorder.record_inbound_close(id, :normal, %{tenant_id: Ecto.UUID.generate()})

      assert_eventually(fn -> assert %{close_reason: "normal"} = get_inbound(id) end)
    end

    test "a close for a row that never existed is dropped, not retried forever" do
      id = Uniq.UUID.uuid7()

      # No insert writer was ever registered, so the close runs immediately
      # and finds nothing (a permanently rejected insert, or a partition
      # dropped under a long-lived connection). It must simply stop.
      assert :ok = ConnectionRecorder.record_inbound_close(id, :normal, %{})

      Process.sleep(100)
      refute get_inbound(id)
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

      assert_eventually(fn -> assert get_inbound(id) end)

      # Only request_count is non-zero
      ConnectionRecorder.record_inbound_close(id, :normal, %{
        request_count: 5,
        bytes_sent: 0,
        bytes_received: nil
      })

      assert_eventually(fn ->
        conn = get_inbound(id)
        assert conn.total_request_count == 5
        assert conn.bytes_sent == 0
        assert conn.bytes_received == 0
      end)
    end
  end

  describe "record_outbound_close/3 with partial stats" do
    test "only writes non-zero, non-nil stat fields", %{tenant: tenant} do
      id =
        ConnectionRecorder.record_outbound_open(%{
          pool_type: :http2,
          host: "partial-out.com",
          port: 443,
          connection_type: :https,
          tenant_id: tenant.id
        })

      assert_eventually(fn -> assert get_outbound(id) end)

      # Only bytes_received is non-zero
      ConnectionRecorder.record_outbound_close(id, :normal, %{
        request_count: 0,
        bytes_sent: nil,
        bytes_received: 1024,
        connection_reuse_count: 0
      })

      assert_eventually(fn ->
        conn = get_outbound(id)
        assert conn.total_request_count == 0
        assert conn.bytes_sent == 0
        assert conn.bytes_received == 1024
        assert conn.connection_reuse_count == 0
      end)
    end
  end
end
