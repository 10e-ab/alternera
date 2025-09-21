defmodule ReactiveProxy.Proxy do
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
    resource ReactiveProxy.Proxy.HttpExchange
    resource ReactiveProxy.Proxy.Settings
    resource ReactiveProxy.Proxy.Mock
    resource ReactiveProxy.Testing.Test

    resource ReactiveProxy.Proxy.PassthroughStats do
      define :by_hosts, action: :by_hosts
    end
  end

  authorization do
    authorize :by_default
  end
end
