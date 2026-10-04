defmodule ReactiveProxy.Proxy.HostTrafficSummaryTest do
  @moduledoc """
  `HostTrafficSummary.for_tenant/3` unions three recorded tables per host.
  What matters here is the byte DIRECTION of each source (two of them face
  the client and are swapped), the merge across sources for one host, and
  the alive-in-window semantics the Connections tab established.
  """

  use ReactiveProxy.DataCase, async: true
  import ReactiveProxy.ListFixtures
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Proxy.HostTrafficSummary
  alias ReactiveProxy.Proxy.OutboundConnection

  setup do
    {:ok, tenant: create_tenant()}
  end

  # `UUIDv7.now/0`, not `DateTime.utc_now/0`: the window's end becomes an id
  # bound, and the fixtures' ids are minted from Erlang system time, which
  # runs ahead of the OS clock while the OS slews it. An OS-clock end then
  # falls below the id of the row created a moment earlier and drops it.
  # The pages pass the same clock (`FrozenWindow`).
  defp window(minutes \\ 60) do
    now = UUIDv7.now()
    {DateTime.add(now, -minutes, :minute), now}
  end

  defp rows!(tenant, {from, to}) do
    {:ok, rows} = HostTrafficSummary.for_tenant(tenant.id, from, to)
    rows
  end

  defp by_host(rows), do: Map.new(rows, &{&1.host, &1})

  # A random UUIDv7 dated at `dt`: the timestamp prefix `from_datetime/1`
  # gives, the random bits of a fresh id. `from_datetime/1` alone is the
  # millisecond's lowest id, so two rows stamped in the same millisecond
  # collide on the primary key.
  defp uuid_at(dt) do
    String.slice(UUIDv7.from_datetime(dt), 0, 14) <>
      String.slice(Ash.UUIDv7.generate(), 14..-1//1)
  end

  # An outbound row whose id carries `connected_at`, so it can sit outside the
  # window; the fixtures stamp insert time, which is always inside it.
  defp outbound_at(tenant, host, connected_at, opts) do
    OutboundConnection
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      pool_type: :http1,
      host: host,
      port: 443,
      connection_type: :https,
      connected_at: connected_at
    })
    |> Ash.Changeset.force_change_attribute(:id, uuid_at(connected_at))
    |> Ash.Changeset.force_change_attribute(:disconnected_at, opts[:disconnected_at])
    |> Ash.Changeset.force_change_attribute(:bytes_sent, opts[:bytes_sent] || 0)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  describe "sources and byte direction" do
    test "outbound connections report bytes from the proxy's side, facing the host", %{
      tenant: tenant
    } do
      create_outbound_connection(tenant, %{
        host: "api.example.test",
        pool_type: :streaming_h1_pool,
        bytes_sent: 100,
        bytes_received: 1_000
      })

      create_outbound_connection(tenant, %{
        host: "api.example.test",
        pool_type: :streaming_h2_holder,
        bytes_sent: 20,
        bytes_received: 200
      })

      assert %{"api.example.test" => row} = tenant |> rows!(window()) |> by_host()
      assert row.connections == 2
      assert row.bytes_sent == 120
      assert row.bytes_received == 1_200
      assert row.bytes_total == 1_320
      assert row.protocols == [:http1, :http2, :tls]
    end

    test "a plaintext outbound connection carries no TLS chip", %{tenant: tenant} do
      create_outbound_connection(tenant, %{
        host: "plain.example.test",
        port: 80,
        connection_type: :http
      })

      assert %{"plain.example.test" => %{protocols: [:http1]}} =
               tenant |> rows!(window()) |> by_host()
    end

    test "passthrough tunnels are read as written: the tunnel loop counts host-facing", %{
      tenant: tenant
    } do
      create_inbound_connection(tenant, %{
        connection_type: :passthrough,
        target_host: "vault.example.test",
        # As `Connect.unified_tunnel_loop/5` writes them: client-to-upstream
        # is `bytes_sent`, upstream-to-client is `bytes_received` — the
        # opposite of every other inbound row.
        bytes_sent: 70,
        bytes_received: 5_000
      })

      assert %{"vault.example.test" => row} = tenant |> rows!(window()) |> by_host()
      assert row.connections == 1
      assert row.bytes_sent == 70
      assert row.bytes_received == 5_000
      assert row.protocols == [:passthrough]
    end

    test "an intercepted inbound connection is not a host of its own", %{tenant: tenant} do
      # Its traffic shows up through the outbound connection it produced;
      # counting the inbound side too would double every intercepted host.
      create_inbound_connection(tenant, %{
        connection_type: :https,
        target_host: "intercepted.example.test",
        bytes_sent: 10,
        bytes_received: 10
      })

      assert rows!(tenant, window()) == []
    end

    test "websocket sessions are read swapped and a wss session carries TLS", %{
      tenant: tenant
    } do
      create_ws_session(tenant, %{
        upstream_host: "app.example.test",
        protocol: "wss",
        # The recorder's convention: server->client is "sent".
        bytes_sent: 300,
        bytes_received: 40
      })

      create_ws_session(tenant, %{upstream_host: "chat.example.test", protocol: "ws"})

      rows = tenant |> rows!(window()) |> by_host()

      assert %{bytes_sent: 40, bytes_received: 300, protocols: [:websocket, :tls]} =
               rows["app.example.test"]

      assert %{protocols: [:websocket]} = rows["chat.example.test"]
    end

    test "one host across sources is one row, with the protocols unioned", %{tenant: tenant} do
      create_outbound_connection(tenant, %{
        host: "app.example.test",
        bytes_sent: 1,
        bytes_received: 2
      })

      create_ws_session(tenant, %{
        upstream_host: "app.example.test",
        protocol: "wss",
        bytes_sent: 20,
        bytes_received: 10
      })

      assert [%{host: "app.example.test"} = row] = rows!(tenant, window())
      assert row.connections == 2
      assert row.bytes_sent == 11
      assert row.bytes_received == 22
      assert row.protocols == [:http1, :websocket, :tls]
    end

    test "rows are ordered by total bytes, busiest host first", %{tenant: tenant} do
      create_outbound_connection(tenant, %{host: "small.example.test", bytes_sent: 1})
      create_outbound_connection(tenant, %{host: "big.example.test", bytes_received: 9_999})
      create_outbound_connection(tenant, %{host: "mid.example.test", bytes_sent: 500})

      assert Enum.map(rows!(tenant, window()), & &1.host) ==
               ["big.example.test", "mid.example.test", "small.example.test"]
    end
  end

  describe "the window" do
    test "a connection is in the window when it was alive during it", %{tenant: tenant} do
      now = DateTime.utc_now()
      {from, to} = {DateTime.add(now, -60, :minute), now}
      # One instant per row: an id derived from a timestamp has no random
      # bits, so two rows pinned to the same instant would collide.
      long_ago = fn seconds -> DateTime.add(now, -180 * 60 + seconds, :second) end

      # Opened and closed before the window: not in it.
      outbound_at(tenant, "gone.example.test", long_ago.(0),
        disconnected_at: DateTime.add(now, -120, :minute),
        bytes_sent: 1
      )

      # Opened before, closed inside: in it, with its lifetime bytes.
      outbound_at(tenant, "closed-inside.example.test", long_ago.(1),
        disconnected_at: DateTime.add(now, -30, :minute),
        bytes_sent: 2
      )

      # Opened before, still open: in it.
      outbound_at(tenant, "still-open.example.test", long_ago.(2), [])

      # Opened after the window ends: not in it.
      outbound_at(tenant, "future.example.test", DateTime.add(now, 5, :minute), bytes_sent: 3)

      hosts = tenant |> rows!({from, to}) |> Enum.map(& &1.host) |> Enum.sort()

      assert hosts == ["closed-inside.example.test", "still-open.example.test"]
    end
  end

  describe "tenancy" do
    test "another tenant's connections are not counted", %{tenant: tenant} do
      other = create_tenant()
      create_outbound_connection(other, %{host: "theirs.example.test", bytes_sent: 1})
      create_outbound_connection(tenant, %{host: "ours.example.test", bytes_sent: 1})

      assert [%{host: "ours.example.test"}] = rows!(tenant, window())
    end

    test "a tenant with nothing recorded gets an empty list", %{tenant: tenant} do
      assert {:ok, []} =
               HostTrafficSummary.for_tenant(tenant.id, elem(window(), 0), elem(window(), 1))
    end
  end
end
