defmodule AlterneraProxy.Proxy do
  @moduledoc """
  The Proxy domain for handling HTTP/HTTPS proxy requests and responses.
  """

  use AlterneraProxy.DomainBoundary,
    top_level?: true,
    deps: [AlterneraProxy, AlterneraProxy.Proxy.Streaming.H1Grammar, AlterneraProxy.SSL],
    exports: :all

  use Ash.Domain,
    validate_config_inclusion?: false,
    extensions: [AshAdmin.Domain, AshJsonApi.Domain]

  admin do
    show? true
  end

  resources do
    resource AlterneraProxy.Proxy.HttpExchange
    resource AlterneraProxy.Proxy.InboundConnection
    resource AlterneraProxy.Proxy.OutboundConnection
    resource AlterneraProxy.Proxy.CertificateError
    resource AlterneraProxy.Proxy.ReverseSite
    resource AlterneraProxy.Proxy.ReverseSiteHostname
    resource AlterneraProxy.Proxy.CallerLimits.Usage
    resource AlterneraProxy.Testing.Test

    resource AlterneraProxy.Proxy.PassthroughStats

    resource AlterneraProxy.Proxy.WebSocketSession

    resource AlterneraProxy.Proxy.WebSocketMessage
  end

  authorization do
    authorize :by_default
  end
end
