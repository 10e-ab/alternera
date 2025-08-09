defmodule App10eProxy.Proxy do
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
    resource App10eProxy.Proxy.ProxyRequest
    resource App10eProxy.Proxy.ProxyResponse
    resource App10eProxy.Proxy.Settings
  end

  authorization do
    authorize :by_default
  end
end
