defmodule App10eProxy.Secrets do
  use AshAuthentication.Secret

  def secret_for(
        [:authentication, :tokens, :signing_secret],
        App10eProxy.Accounts.User,
        _opts,
        _context
      ) do
    Application.fetch_env(:app_10e_proxy, :token_signing_secret)
  end
end
