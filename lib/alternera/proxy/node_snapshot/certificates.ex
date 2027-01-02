defmodule Alternera.Proxy.NodeSnapshot.Certificates do
  @moduledoc """
  The certificates a node needs of a tenant after a start without the database:
  its own authority, which signs for hosts never seen before, and the
  authorities its upstreams are checked against. `SiteCache` keeps the ones that
  sites are served with.
  """

  alias Alternera.KeptReads
  alias Alternera.SettingsCache
  alias Alternera.SSL.CertificateManager
  alias Alternera.SSL.CertificateVerifier

  @doc "Has those of `tenant_id` read and kept, and forgets the ones no longer used."
  @spec warm(String.t()) :: :ok
  def warm(tenant_id) do
    CertificateVerifier.warm(tenant_id)

    case SettingsCache.get_active_certificate_id(tenant_id) do
      id when is_binary(id) ->
        KeptReads.have({:tenant_certificate, tenant_id, id}, fn ->
          CertificateManager.tenant_certificate(id, tenant_id)
        end)

        KeptReads.retain(:tenant_certificate, tenant_id, [[id]])

      _none ->
        KeptReads.retain(:tenant_certificate, tenant_id, [])
    end
  end
end
