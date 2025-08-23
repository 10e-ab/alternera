defmodule AliveProxy.Accounts do
  use Ash.Domain, otp_app: :alive_proxy, extensions: [AshAdmin.Domain]

  admin do
    show? true
  end

  resources do
    resource AliveProxy.Accounts.Token
    resource AliveProxy.Accounts.User
    resource AliveProxy.Accounts.Tenant
    resource AliveProxy.Accounts.UserTenantMembership
    resource AliveProxy.Accounts.ApiKey
    resource AliveProxy.Accounts.ProxyUser
    resource AliveProxy.Accounts.ProxyCredential  # Keep for migration
    resource AliveProxy.Accounts.ProxyIpAddress
  end
end
