defmodule Alternera.Proxy.ConnectionRecorderWouldRefuseTest do
  @moduledoc """
  The recorder marks a connection `key_exchange_would_refuse` when the
  tenant's key exchange policy for its host is Require in report-only mode
  and the connection was not post-quantum, on the row and on the broadcast
  the Monitor reads; never for a leg the policy cannot act on.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.Tenant
  alias Alternera.Proxy.ConnectionRecorder
  alias Alternera.Settings
  alias Alternera.StreamBuffer
  alias Alternera.StreamTypes

  setup do
    tenant = create_tenant()

    {:ok, tenant} =
      Tenant.update(
        tenant,
        %{
          key_exchange_upstream: :require,
          key_exchange_client: :require,
          key_exchange_exceptions: [
            %{
              "pattern" => "legacy.example.test",
              "direction" => "upstream",
              "setting" => "allow_classical",
              "reason" => "Old appliance"
            }
          ]
        },
        authorize?: false
      )

    Settings.update_tenant_settings(tenant.id, tenant)
    {:ok, tenant: tenant}
  end

  defp outbound(tenant, host, tls, group) do
    stream = StreamTypes.outbound_connections(tenant.id)
    StreamBuffer.subscribe([stream], self(), active_tab: "connections", paused: false)

    ConnectionRecorder.record_outbound_open(%{
      pool_type: :http1,
      host: host,
      port: 443,
      connection_type: :https,
      tenant_id: tenant.id,
      tls_version: tls,
      key_exchange: group
    })

    assert_receive {:stream_batch, ^stream, %{messages: [{:outbound_open, payload}]}}, 5_000
    StreamBuffer.unsubscribe(self())
    payload.key_exchange_would_refuse
  end

  defp inbound(tenant, attrs) do
    stream = StreamTypes.inbound_connections(tenant.id)
    StreamBuffer.subscribe([stream], self(), active_tab: "connections", paused: false)

    ConnectionRecorder.record_inbound_open(
      Map.merge(
        %{
          connection_id: "1",
          connection_type: :https,
          client_ip: "127.0.0.1",
          client_port: 54_321,
          target_host: "shop.example.test",
          target_port: 443,
          tenant_id: tenant.id,
          tls_version: "TLS 1.3",
          key_exchange: "x25519"
        },
        attrs
      )
    )

    assert_receive {:stream_batch, ^stream, %{messages: [{:inbound_open, payload}]}}, 5_000
    StreamBuffer.unsubscribe(self())
    payload.key_exchange_would_refuse
  end

  test "an upstream connection that was not post-quantum is marked", %{tenant: tenant} do
    assert outbound(tenant, "erp.example.test", "TLSv1.3", "x25519") == true
    assert outbound(tenant, "old.example.test", "TLSv1.2", "secp256r1") == true
    assert outbound(tenant, "bank.example.test", "TLSv1.3", "X25519MLKEM768") == nil
    # No TLS, or nothing recorded about the group: nothing claimed.
    assert outbound(tenant, "plain.example.test", nil, nil) == nil
    # An exception exempts the host.
    assert outbound(tenant, "legacy.example.test", "TLSv1.3", "x25519") == nil
  end

  test "a client connection is marked by its SNI, but never a passthrough or the ingress's own TLS",
       %{tenant: tenant} do
    assert inbound(tenant, %{sni_hostname: "shop.example.test"}) == true
    assert inbound(tenant, %{key_exchange: "X25519MLKEM768"}) == nil
    assert inbound(tenant, %{connection_type: :passthrough}) == nil
    assert inbound(tenant, %{tls_to_proxy: true}) == nil
  end

  test "a reverse site's connection is marked by the mode its handshake ran under",
       %{tenant: tenant} do
    # The tenant requires report-only; a site that prefers marks nothing,
    # and one in report-only marks what the tenant alone would not.
    assert inbound(tenant, %{key_exchange_mode: :prefer}) == nil
    assert inbound(tenant, %{key_exchange_mode: :report})

    assert inbound(tenant, %{key_exchange_mode: :report, key_exchange: "x25519mlkem768"}) ==
             nil
  end

  test "nothing is marked while the tenant prefers post-quantum" do
    tenant = create_tenant()
    Settings.update_tenant_settings(tenant.id, tenant)

    assert outbound(tenant, "erp.example.test", "TLSv1.3", "x25519") == nil
    assert inbound(tenant, %{}) == nil
  end
end
