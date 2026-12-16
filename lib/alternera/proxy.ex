defmodule Alternera.Proxy do
  @moduledoc """
  The Proxy domain for handling HTTP/HTTPS proxy requests and responses.
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.Proxy.Streaming.H1Grammar, Alternera.SSL],
    exports: :all

  use Ash.Domain,
    validate_config_inclusion?: false,
    extensions: [AshAdmin.Domain, AshJsonApi.Domain]

  admin do
    show? true
  end

  resources do
    resource Alternera.Proxy.HttpExchange
    resource Alternera.Proxy.InboundConnection
    resource Alternera.Proxy.OutboundConnection
    resource Alternera.Proxy.CertificateError
    resource Alternera.Proxy.ReverseSite
    resource Alternera.Proxy.ReverseSiteHostname
    resource Alternera.Proxy.ClientLimits.Usage
    resource Alternera.Proxy.ClientUse.Minute
    resource Alternera.Proxy.ClientUse.Refusal
    resource Alternera.Proxy.ClientUse.UnknownKey
    resource Alternera.Testing.Test

    resource Alternera.Proxy.PassthroughStats

    resource Alternera.Proxy.WebSocketSession

    resource Alternera.Proxy.WebSocketMessage
  end

  authorization do
    authorize :by_default
  end
end
