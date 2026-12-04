defmodule Alternera.SSL do
  @moduledoc """
  Domain for SSL certificate management.
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.Proxy.Streaming.H1Grammar],
    exports: :all

  use Ash.Domain, otp_app: :alternera, extensions: [AshJsonApi.Domain]

  resources do
    resource Alternera.SSL.TenantCertificate
    resource Alternera.SSL.UpstreamCaCertificate
    resource Alternera.SSL.ServerCertificate
    resource Alternera.SSL.UpstreamClientCertificate
    resource Alternera.SSL.ProxyClientCertificate
    resource Alternera.SSL.EndpointCertificate
    resource Alternera.SSL.ProxyClientCertificateTombstone
    resource Alternera.SSL.TrustedRoot
    resource Alternera.SSL.BlockedCertificate
    resource Alternera.SSL.TenantCertificateDistrust
  end
end
