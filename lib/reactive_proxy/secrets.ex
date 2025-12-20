defmodule ReactiveProxy.Secrets do
  @moduledoc """
  Secret management for AshAuthentication.
  """
  use AshAuthentication.Secret

  def secret_for(
        [:authentication, :tokens, :signing_secret],
        ReactiveProxy.Accounts.User,
        _opts,
        _context
      ) do
    Application.fetch_env(:reactive_proxy, :token_signing_secret)
  end
end
