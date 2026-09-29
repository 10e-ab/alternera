defmodule ReactiveProxy.Proxy do
  @moduledoc """
  The Proxy domain for handling HTTP/HTTPS proxy requests and responses.
  """

  use Ash.Domain,
    validate_config_inclusion?: false,
    extensions: [AshAdmin.Domain, AshJsonApi.Domain]

  admin do
    show? true
  end

  resources do
    resource ReactiveProxy.Proxy.HttpExchange
    resource ReactiveProxy.Proxy.InboundConnection
    resource ReactiveProxy.Proxy.OutboundConnection
    resource ReactiveProxy.Proxy.CertificateError
    resource ReactiveProxy.Proxy.ReverseSite
    resource ReactiveProxy.Proxy.ReverseSiteHostname
    resource ReactiveProxy.Testing.Test

    resource ReactiveProxy.Proxy.PassthroughStats do
    end

    resource ReactiveProxy.Proxy.WebSocketSession do
      define :get_by_session_id, action: :read, get_by: [:session_id]
    end

    resource ReactiveProxy.Proxy.WebSocketMessage do
    end
  end

  authorization do
    authorize :by_default
  end
end
