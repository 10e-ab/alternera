defmodule AliveProxy.Proxy do
  @moduledoc """
  The Proxy domain for handling HTTP/HTTPS proxy requests and responses.
  """

  use Ash.Domain,
    validate_config_inclusion?: false,
    extensions: [AshAdmin.Domain]

  admin do
    show? true
  end

  resources do
    resource AliveProxy.Proxy.ProxyRequest
    resource AliveProxy.Proxy.ProxyResponse
    resource AliveProxy.Proxy.HttpExchange
    resource AliveProxy.Proxy.Settings
    resource AliveProxy.Proxy.Mock
  end

  authorization do
    authorize :by_default
  end
end
