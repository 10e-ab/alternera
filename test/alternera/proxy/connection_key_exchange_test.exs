defmodule Alternera.Proxy.ConnectionKeyExchangeTest do
  @moduledoc """
  `Proxy.ConnectionKeyExchange.of_exchange/1`: a recorded exchange's two
  connection rows read as the words a `key_exchange` condition compares, for
  a preview, in both spellings the rows give TLS 1.3.
  """
  use Alternera.DataCase, async: true
  import Alternera.ListFixtures
  import Alternera.TestHelpers, only: [create_tenant: 0]

  alias Alternera.Proxy.ConnectionKeyExchange

  setup do
    {:ok, tenant: create_tenant()}
  end

  test "reads the inbound and the outbound row", %{tenant: tenant} do
    inbound =
      create_inbound_connection(tenant, %{tls_version: "TLS 1.3", key_exchange: "X25519MLKEM768"})

    outbound = create_outbound_connection(tenant, %{key_exchange: "x25519"})
    force_tls_version(outbound, "TLSv1.3")

    assert ConnectionKeyExchange.of_exchange(%{
             tenant_id: tenant.id,
             inbound_connection_id: inbound.id,
             outbound_connection_id: outbound.id
           }) == %{key_exchange: "post_quantum", upstream_key_exchange: "classical"}
  end

  test "a plain row is Not TLS, TLS 1.2 is tls12", %{tenant: tenant} do
    inbound = create_inbound_connection(tenant, %{connection_type: :http})
    outbound = create_outbound_connection(tenant, %{key_exchange: "secp256r1"})
    force_tls_version(outbound, "TLSv1.2")

    assert ConnectionKeyExchange.of_exchange(%{
             tenant_id: tenant.id,
             inbound_connection_id: inbound.id,
             outbound_connection_id: outbound.id
           }) == %{key_exchange: "none", upstream_key_exchange: "tls12"}
  end

  test "an HTTPS row that recorded no TLS version is unknown, not Not TLS", %{tenant: tenant} do
    inbound = create_inbound_connection(tenant, %{connection_type: :https})
    outbound = create_outbound_connection(tenant, %{connection_type: :https})

    assert ConnectionKeyExchange.of_exchange(%{
             tenant_id: tenant.id,
             inbound_connection_id: inbound.id,
             outbound_connection_id: outbound.id
           }) == %{key_exchange: nil, upstream_key_exchange: nil}
  end

  test "no row, another tenant's row or no ids read as unknown", %{tenant: tenant} do
    other = create_tenant()
    inbound = create_inbound_connection(other, %{tls_version: "TLS 1.3", key_exchange: "x25519"})

    assert ConnectionKeyExchange.of_exchange(%{
             tenant_id: tenant.id,
             inbound_connection_id: inbound.id,
             outbound_connection_id: Ecto.UUID.generate()
           }) == %{key_exchange: nil, upstream_key_exchange: nil}

    assert ConnectionKeyExchange.of_exchange(%{tenant_id: tenant.id}) ==
             %{key_exchange: nil, upstream_key_exchange: nil}
  end

  defp force_tls_version(outbound, version) do
    {:ok, id} = Ecto.UUID.dump(outbound.id)

    Alternera.Repo.query!("UPDATE outbound_connections SET tls_version = $1 WHERE id = $2", [
      version,
      id
    ])
  end
end
