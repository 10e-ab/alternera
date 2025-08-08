defmodule App10eProxy.Accounts do
  use Ash.Domain, otp_app: :app_10e_proxy, extensions: [AshAdmin.Domain]

  admin do
    show? true
  end

  resources do
    resource App10eProxy.Accounts.Token
    resource App10eProxy.Accounts.User
    resource App10eProxy.Accounts.ApiKey
  end
end
