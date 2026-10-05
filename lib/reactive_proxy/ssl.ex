defmodule ReactiveProxy.SSL do
  @moduledoc """
  Domain for SSL certificate management.
  """

  use Ash.Domain, otp_app: :reactive_proxy, extensions: [AshJsonApi.Domain]

  resources do
    resource ReactiveProxy.SSL.TenantCertificate
    resource ReactiveProxy.SSL.UpstreamCaCertificate
    resource ReactiveProxy.SSL.ServerCertificate
    resource ReactiveProxy.SSL.UpstreamClientCertificate
    resource ReactiveProxy.SSL.ProxyClientCertificate
    resource ReactiveProxy.SSL.EndpointCertificate
    resource ReactiveProxy.SSL.ProxyClientCertificateTombstone
  end
end
