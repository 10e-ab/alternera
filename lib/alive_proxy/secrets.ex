defmodule AliveProxy.Secrets do
  use AshAuthentication.Secret

  def secret_for(
        [:authentication, :tokens, :signing_secret],
        AliveProxy.Accounts.User,
        _opts,
        _context
      ) do
    Application.fetch_env(:alive_proxy, :token_signing_secret)
  end
end
