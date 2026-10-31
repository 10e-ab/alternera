defmodule AlterneraProxy.SSL do
  @moduledoc """
  Domain for SSL certificate management.
  """

  use AlterneraProxy.DomainBoundary,
    top_level?: true,
    deps: [AlterneraProxy],
    dirty_xrefs: [
      AlterneraProxy.Proxy.PoolManager,
      AlterneraProxy.Proxy.SecureIngress,
      AlterneraProxy.Proxy.SsrfProtection,
      AlterneraProxy.Proxy.Streaming.H1Grammar,
      AlterneraProxy.Proxy.Streaming.SelfLoopGuard
    ],
    exports: :all

  use Ash.Domain, otp_app: :alternera_proxy, extensions: [AshJsonApi.Domain]

  resources do
    resource AlterneraProxy.SSL.TenantCertificate
    resource AlterneraProxy.SSL.UpstreamCaCertificate
    resource AlterneraProxy.SSL.ServerCertificate
    resource AlterneraProxy.SSL.UpstreamClientCertificate
    resource AlterneraProxy.SSL.ProxyClientCertificate
    resource AlterneraProxy.SSL.EndpointCertificate
    resource AlterneraProxy.SSL.ProxyClientCertificateTombstone
  end
end
